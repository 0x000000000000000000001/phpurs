-- | General direct-effect lowering and small-leaf effect inlining for
-- | intra-module and cross-module `Effect`/`ST` functions.
-- |
-- | Identifies module functions (`PhpNativeFunction`, `PhpPrivateFunction`)
-- | whose body returns a zero-argument `Effect`/`ST` thunk closure (either as a
-- | single return or across all return paths of a prologue/branch body). For
-- | every used intra-module target and eligible exported target, this pass:
-- |   1. Emits a direct `PhpPrivateFunction` companion `f__phpurs_eff(args...)`
-- |      executing the unwrapped body with zero thunk closure allocation.
-- |   2. Rewrites every intra-module `\phpurs_execute_effect(f(args...))` call
-- |      to `f__phpurs_eff(args...)` (while `Printer.Expr` rewrites cross-module
-- |      calls using the companion's arity entry).
-- |   3. Delegates single-thunk wrappers to `f__phpurs_eff` (preserving lazy
-- |      public contracts and exact prologue timing for multi-return functions),
-- |      dropping dead private wrappers that are never referenced.
-- |   4. Inlines compact, non-recursive leaf `f__phpurs_eff` bodies directly at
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
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (astNodeCount)
import Phpurs.PhpPass.EffectDirect.Analyze (collectEffectTargets, collectInlineCandidates)
import Phpurs.PhpPass.EffectDirect.Rewrite
  ( buildEffToId
  , inlineLeafInStmts
  , inlineLeafInStmtsWithPrefix
  , rewriteExecInExpr
  , rewriteExecInStmts
  )
import Phpurs.PhpPass.EffectDirect.Support
  ( EffectTarget
  , InlineCandidate
  , effSuffix
  , mentionsDeclInStmts
  , mentionsEffNameInStmts
  )
import Phpurs.PhpPass.StArrayHoist.Fold (foldStmts)

type RewrittenTarget = { target :: EffectTarget, body :: Array PhpExpr, used :: Set String }
type RewrittenDecl = { decl :: PhpDecl, used :: Set String }

optimize :: PhpFile -> PhpFile
optimize file =
  if A.null file.namespace then file
  else
    let
      { localToId, targets } = collectEffectTargets file.namespace file.decls
    in
      if Map.isEmpty targets then file
      else applyEffectDirect file localToId targets

shouldExportEff :: EffectTarget -> Boolean
shouldExportEff target =
  not target.isPrivate
    && (target.isSingleThunk || astNodeCount target.body <= Budget.effectDirectExportMaxNodes)

applyEffectDirect
  :: PhpFile -> Map String String -> Map String EffectTarget -> PhpFile
applyEffectDirect file localToId targets =
  let
    ns = file.namespace
    effToId = buildEffToId targets
    rewrittenTargets = Map.fromFoldable
      ( map
          ( \(Tuple declId target) ->
              let
                r = rewriteExecInStmts ns localToId targets effToId target.body
              in
                Tuple declId { target, body: r.stmts, used: r.used }
          )
          (Map.toUnfoldable targets :: Array (Tuple String EffectTarget))
      )
    rewrittenOther = map (rewriteDeclAll ns localToId targets effToId) file.decls
    directUsed = foldl (\acc r -> Set.union acc r.used) Set.empty rewrittenOther
    internalUsed = foldl
      (\acc rt -> Set.union acc rt.used)
      Set.empty
      (Map.values rewrittenTargets)
    activeIds = Set.union directUsed internalUsed
    usedTargets = A.mapMaybe
      ( \(Tuple declId rt) ->
          if Set.member declId activeIds || shouldExportEff rt.target then Just rt
          else Nothing
      )
      (Map.toUnfoldable rewrittenTargets :: Array (Tuple String RewrittenTarget))
  in
    if A.null usedTargets then file
    else finalizeDecls file rewrittenOther rewrittenTargets usedTargets

rewriteDeclAll
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Map String String
  -> PhpDecl
  -> RewrittenDecl
rewriteDeclAll ns localToId targets effToId decl = case Map.lookup decl.identifier targets of
  Just t | t.isSingleThunk -> { decl, used: Set.empty }
  _ -> rewriteDeclBody ns localToId targets effToId decl

rewriteDeclBody
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Map String String
  -> PhpDecl
  -> RewrittenDecl
rewriteDeclBody ns localToId targets effToId decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    wrapBody (PhpNativeFunction name args ret) body
  PhpPrivateFunction name args ret body ->
    wrapBody (PhpPrivateFunction name args ret) body
  PhpUncurriedFunction name args ret body ->
    wrapBody (PhpUncurriedFunction name args ret) body
  PhpCompactLoop name args ret body ->
    wrapBody (PhpCompactLoop name args ret) body
  PhpGlobalAssign name rhs ->
    let
      r = rewriteExecInExpr ns localToId targets effToId rhs
    in
      { decl: decl { expression = PhpGlobalAssign name r.expr }, used: r.used }
  _ -> { decl, used: Set.empty }
  where
  wrapBody mk body =
    let
      r = rewriteExecInStmts ns localToId targets effToId body
    in
      { decl: decl { expression = mk r.stmts }, used: r.used }

finalizeDecls
  :: PhpFile
  -> Array RewrittenDecl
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
    -- Left-biased union: prefer round-1 `foldStmts`-simplified bodies over round-0.
    inlineMap2 = Map.union
      (collectInlineCandidates ns (map (\rt -> { target: rt.target, body: rt.body }) round1Targets))
      inlineMap1
    inlinedEffDecls = map (buildEffDecl inlineMap2) round1Targets
    otherDecls = map (rebuildOrigDecl inlineMap2 rewrittenTargets usedMap) rewrittenOther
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
          case A.find (\rt -> rt.target.declId <> effSuffix == d.identifier) usedTargets of
            Nothing -> true
            Just rt ->
              shouldExportEff rt.target
                || mentionsEffNameInStmts rt.target.effPhpName finalOrigStmts
                || mentionsEffNameInStmts rt.target.effPhpName (effBodyStmtsFor d.identifier)
      )
      inlinedEffDecls
  in
    file { decls = keptOrigDecls <> keptEffDecls }

buildEffDecl :: Map String InlineCandidate -> RewrittenTarget -> PhpDecl
buildEffDecl inlineMap rt =
  let
    body = inlineLeafInStmtsWithPrefix "__ed2_" (Map.delete rt.target.effPhpName inlineMap) rt.body
  in
    { identifier: rt.target.declId <> effSuffix
    , expression: PhpPrivateFunction rt.target.effFuncName rt.target.args "" body
    }

rebuildOrigDecl
  :: Map String InlineCandidate
  -> Map String RewrittenTarget
  -> Map String RewrittenTarget
  -> RewrittenDecl
  -> PhpDecl
rebuildOrigDecl inlineMap rewrittenTargets usedMap entry =
  case Map.lookup entry.decl.identifier usedMap of
    Just rt | rt.target.isSingleThunk -> delegateWrapper entry.decl rt.target
    Just _ -> inlineDeclBody inlineMap entry.decl
    Nothing -> case Map.lookup entry.decl.identifier rewrittenTargets of
      Just rt | rt.target.isSingleThunk -> rewrapThunkBody inlineMap entry.decl rt
      _ -> inlineDeclBody inlineMap entry.decl

rewrapThunkBody :: Map String InlineCandidate -> PhpDecl -> RewrittenTarget -> PhpDecl
rewrapThunkBody inlineMap decl rt =
  let
    body = inlineLeafInStmts inlineMap rt.body
    replaceThunk = case _ of
      [ PhpReturn (PhpFunction caps [] "" _) ] ->
        Just [ PhpReturn (PhpFunction caps [] "" body) ]
      [ PhpLabel l, PhpReturn (PhpFunction caps [] "" _) ] ->
        Just [ PhpLabel l, PhpReturn (PhpFunction caps [] "" body) ]
      _ -> Nothing
  in
    case decl.expression of
      PhpNativeFunction name args ret stmts | Just stmts' <- replaceThunk stmts ->
        decl { expression = PhpNativeFunction name args ret stmts' }
      PhpPrivateFunction name args ret stmts | Just stmts' <- replaceThunk stmts ->
        decl { expression = PhpPrivateFunction name args ret stmts' }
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
