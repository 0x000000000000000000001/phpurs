-- | General direct-effect lowering and small-leaf effect inlining for
-- | intra-module `Effect`/`ST` functions.
-- |
-- | Identifies module functions (`PhpNativeFunction`, `PhpPrivateFunction`)
-- | whose body returns a zero-argument `Effect`/`ST` thunk closure. Whenever
-- | at least one intra-module call site immediately executes that thunk via
-- | `\phpurs_execute_effect(f(args...))`, this pass:
-- |   1. Emits a direct `PhpPrivateFunction` companion `f__phpurs_eff(args...)`
-- |      executing the unwrapped body with zero thunk closure allocation.
-- |   2. Rewrites every intra-module `\phpurs_execute_effect(f(args...))` call
-- |      to `f__phpurs_eff(args...)` (and rewrites `f`'s wrapper to delegate to
-- |      `f__phpurs_eff`, dropping dead private wrappers that are never referenced).
-- |   3. Inlines compact, non-recursive leaf `f__phpurs_eff` bodies directly at
-- |      statement-level call sites with alpha-renamed locals and labels.
module Phpurs.PhpPass.EffectDirect (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpPass.EffectDirect.Analyze (collectEffectTargets, collectInlineCandidates)
import Phpurs.PhpPass.EffectDirect.Rewrite
  ( inlineLeafInStmts
  , inlineLeafInStmtsWithPrefix
  , rewriteExecInExpr
  , rewriteExecInStmts
  )
import Phpurs.PhpPass.EffectDirect.Support
  ( EffectTarget
  , InlineCandidate
  , mentionsDeclInStmts
  , mentionsEffNameInStmts
  )
import Phpurs.PhpPass.StArrayHoist.Fold (foldStmts)

type RewrittenTarget = { target :: EffectTarget, body :: Array PhpExpr, used :: Set String }

optimize :: PhpFile -> PhpFile
optimize file =
  if A.null file.namespace then file
  else
    let
      { localToId, targets } = collectEffectTargets file.namespace file.decls
    in
      if Map.isEmpty targets then file
      else applyEffectDirect file localToId targets

applyEffectDirect
  :: PhpFile -> Map String String -> Map String EffectTarget -> PhpFile
applyEffectDirect file localToId targets =
  let
    ns = file.namespace
    rewrittenTargets = Map.fromFoldable
      ( map
          ( \(Tuple declId target) ->
              let
                r = rewriteExecInStmts ns localToId targets target.body
              in
                Tuple declId { target, body: r.stmts, used: r.used }
          )
          (Map.toUnfoldable targets :: Array (Tuple String EffectTarget))
      )
    rewrittenOther = map (rewriteNonTargetDecl ns localToId targets) file.decls
    directUsed = foldl (\acc r -> Set.union acc r.used) Set.empty rewrittenOther
    internalUsed = foldl
      (\acc rt -> Set.union acc rt.used)
      Set.empty
      (Map.values rewrittenTargets)
    activeIds = Set.union directUsed internalUsed
    usedTargets = A.mapMaybe
      ( \(Tuple declId rt) ->
          if Set.member declId activeIds then Just rt else Nothing
      )
      (Map.toUnfoldable rewrittenTargets :: Array (Tuple String RewrittenTarget))
  in
    if A.null usedTargets then file
    else finalizeDecls file rewrittenOther rewrittenTargets usedTargets

rewriteNonTargetDecl
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> PhpDecl
  -> { decl :: PhpDecl, isTarget :: Boolean, used :: Set String }
rewriteNonTargetDecl ns localToId targets decl =
  if Map.member decl.identifier targets then
    { decl, isTarget: true, used: Set.empty }
  else case decl.expression of
    PhpNativeFunction name args ret body ->
      let
        r = rewriteExecInStmts ns localToId targets body
      in
        { decl: decl { expression = PhpNativeFunction name args ret r.stmts }
        , isTarget: false
        , used: r.used
        }
    PhpPrivateFunction name args ret body ->
      let
        r = rewriteExecInStmts ns localToId targets body
      in
        { decl: decl { expression = PhpPrivateFunction name args ret r.stmts }
        , isTarget: false
        , used: r.used
        }
    PhpUncurriedFunction name args ret body ->
      let
        r = rewriteExecInStmts ns localToId targets body
      in
        { decl: decl { expression = PhpUncurriedFunction name args ret r.stmts }
        , isTarget: false
        , used: r.used
        }
    PhpCompactLoop name args ret body ->
      let
        r = rewriteExecInStmts ns localToId targets body
      in
        { decl: decl { expression = PhpCompactLoop name args ret r.stmts }
        , isTarget: false
        , used: r.used
        }
    PhpGlobalAssign name rhs ->
      let
        r = rewriteExecInExpr ns localToId targets rhs
      in
        { decl: decl { expression = PhpGlobalAssign name r.expr }
        , isTarget: false
        , used: r.used
        }
    _ -> { decl, isTarget: false, used: Set.empty }

finalizeDecls
  :: PhpFile
  -> Array { decl :: PhpDecl, isTarget :: Boolean, used :: Set String }
  -> Map String RewrittenTarget
  -> Array RewrittenTarget
  -> PhpFile
finalizeDecls file rewrittenOther rewrittenTargets usedTargets =
  let
    ns = file.namespace
    usedMap = Map.fromFoldable (map (\rt -> Tuple rt.target.declId rt) usedTargets)
    inlineMap1 = collectInlineCandidates ns
      (map (\rt -> { target: rt.target, body: rt.body }) usedTargets)
    round1Targets = map
      ( \rt ->
          rt
            { body = foldStmts
                (inlineLeafInStmts (Map.delete rt.target.effPhpName inlineMap1) rt.body)
            }
      )
      usedTargets
    inlineMap2 = Map.union inlineMap1
      (collectInlineCandidates ns (map (\rt -> { target: rt.target, body: rt.body }) round1Targets))
    inlinedEffDecls = map (buildEffDecl inlineMap2) round1Targets
    otherDecls = A.mapMaybe (rebuildOrigDecl inlineMap2 rewrittenTargets usedMap) rewrittenOther
    allActiveStmts = A.concatMap declBodyStmts inlinedEffDecls <> A.concatMap declBodyStmts
      otherDecls
    keptOrigDecls = A.filter (keepOrigDecl ns usedMap allActiveStmts) otherDecls
    finalOrigStmts = A.concatMap declBodyStmts keptOrigDecls
    effBodyStmtsFor skipId =
      A.concatMap
        (\d -> if d.identifier == skipId then [] else declBodyStmts d)
        inlinedEffDecls
    keptEffDecls = A.filter
      ( \d ->
          case A.find (\rt -> rt.target.declId <> "__phpurs_eff" == d.identifier) usedTargets of
            Nothing -> true
            Just rt ->
              mentionsEffNameInStmts rt.target.effPhpName finalOrigStmts
                || mentionsEffNameInStmts rt.target.effPhpName (effBodyStmtsFor d.identifier)
      )
      inlinedEffDecls
  in
    file { decls = keptEffDecls <> keptOrigDecls }

buildEffDecl :: Map String InlineCandidate -> RewrittenTarget -> PhpDecl
buildEffDecl inlineMap rt =
  let
    body = inlineLeafInStmtsWithPrefix "__ed2_" (Map.delete rt.target.effPhpName inlineMap) rt.body
  in
    { identifier: rt.target.declId <> "__phpurs_eff"
    , expression: PhpPrivateFunction rt.target.effFuncName rt.target.args "" body
    }

rebuildOrigDecl
  :: Map String InlineCandidate
  -> Map String RewrittenTarget
  -> Map String RewrittenTarget
  -> { decl :: PhpDecl, isTarget :: Boolean, used :: Set String }
  -> Maybe PhpDecl
rebuildOrigDecl inlineMap rewrittenTargets usedMap entry =
  case Map.lookup entry.decl.identifier usedMap of
    Just rt -> Just (delegateWrapper entry.decl rt.target)
    Nothing -> case Map.lookup entry.decl.identifier rewrittenTargets of
      Just rt -> Just (rewrapThunkBody inlineMap entry.decl rt)
      Nothing -> Just (inlineDeclBody inlineMap entry.decl)

rewrapThunkBody :: Map String InlineCandidate -> PhpDecl -> RewrittenTarget -> PhpDecl
rewrapThunkBody inlineMap decl rt =
  let
    body = inlineLeafInStmts inlineMap rt.body
  in
    case decl.expression of
      PhpNativeFunction name args ret [ PhpReturn (PhpFunction caps [] "" _) ] ->
        decl
          { expression = PhpNativeFunction name args ret
              [ PhpReturn (PhpFunction caps [] "" body) ]
          }
      PhpNativeFunction name args ret [ PhpLabel l, PhpReturn (PhpFunction caps [] "" _) ] ->
        decl
          { expression = PhpNativeFunction name args ret
              [ PhpLabel l, PhpReturn (PhpFunction caps [] "" body) ]
          }
      PhpPrivateFunction name args ret [ PhpReturn (PhpFunction caps [] "" _) ] ->
        decl
          { expression = PhpPrivateFunction name args ret
              [ PhpReturn (PhpFunction caps [] "" body) ]
          }
      PhpPrivateFunction name args ret [ PhpLabel l, PhpReturn (PhpFunction caps [] "" _) ] ->
        decl
          { expression = PhpPrivateFunction name args ret
              [ PhpLabel l, PhpReturn (PhpFunction caps [] "" body) ]
          }
      _ -> decl

delegateWrapper :: PhpDecl -> EffectTarget -> PhpDecl
delegateWrapper decl target =
  let
    paramNames = map _.name target.args
    call = PhpNamedCall target.effPhpName (map PhpVar paramNames)
    thunk = [ PhpReturn (PhpFunction paramNames [] "" [ PhpReturn call ]) ]
  in
    case decl.expression of
      PhpNativeFunction name args ret _ ->
        decl { expression = PhpNativeFunction name args ret thunk }
      PhpPrivateFunction name args ret _ ->
        decl { expression = PhpPrivateFunction name args ret thunk }
      _ -> decl

keepOrigDecl :: Array String -> Map String RewrittenTarget -> Array PhpExpr -> PhpDecl -> Boolean
keepOrigDecl ns usedMap allStmts decl = case Map.lookup decl.identifier usedMap of
  Just rt | rt.target.isPrivate ->
    mentionsDeclInStmts ns rt.target.localName allStmts
  _ -> true

inlineDeclBody :: Map String InlineCandidate -> PhpDecl -> PhpDecl
inlineDeclBody inlineMap decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl { expression = PhpNativeFunction name args ret (inlineLeafInStmts inlineMap body) }
  PhpPrivateFunction name args ret body ->
    decl { expression = PhpPrivateFunction name args ret (inlineLeafInStmts inlineMap body) }
  PhpUncurriedFunction name args ret body ->
    decl { expression = PhpUncurriedFunction name args ret (inlineLeafInStmts inlineMap body) }
  PhpCompactLoop name args ret body ->
    decl { expression = PhpCompactLoop name args ret (inlineLeafInStmts inlineMap body) }
  PhpGlobalAssign name (PhpFunction caps ps ret body) ->
    decl
      { expression = PhpGlobalAssign name
          (PhpFunction caps ps ret (inlineLeafInStmts inlineMap body))
      }
  _ -> decl

declBodyStmts :: PhpDecl -> Array PhpExpr
declBodyStmts decl = case decl.expression of
  PhpNativeFunction _ _ _ body -> body
  PhpPrivateFunction _ _ _ body -> body
  PhpUncurriedFunction _ _ _ body -> body
  PhpCompactLoop _ _ _ body -> body
  PhpGlobalAssign _ rhs -> [ rhs ]
  other -> [ other ]
