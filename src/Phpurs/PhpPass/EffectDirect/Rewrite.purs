-- | Call-site rewriting and alpha-renaming leaf inliner for
-- | `Phpurs.PhpPass.EffectDirect`.
module Phpurs.PhpPass.EffectDirect.Rewrite
  ( buildEffToId
  , inlineLeafInStmts
  , inlineLeafInStmtsWithPrefix
  , rewriteExecInExpr
  , rewriteExecInStmts
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars)
import Phpurs.PhpAst.Traversal (children, mapChildren)
import Phpurs.PhpPass.EffectDirect.Support
  ( EffectTarget
  , InlineCandidate
  , isEffectExecCall
  , isPureDiscardable
  , matchEffectTargetCall
  )

type ExecCtx =
  { ns :: Array String
  , localToId :: Map String String
  , targets :: Map String EffectTarget
  }

buildEffToId :: Map String EffectTarget -> Map String String
buildEffToId targets = Map.fromFoldable
  ( map (\(Tuple declId t) -> Tuple t.effPhpName declId)
      (Map.toUnfoldable targets :: Array (Tuple String EffectTarget))
  )

rewriteExecInStmts
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Map String String
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, used :: Set String }
rewriteExecInStmts ns localToId targets effToId stmts =
  let
    ctx = { ns, localToId, targets }
    stmts' = map (rewriteExpr ctx) stmts
  in
    { stmts: stmts', used: collectUsedInStmts effToId stmts' }

rewriteExecInExpr
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Map String String
  -> PhpExpr
  -> { expr :: PhpExpr, used :: Set String }
rewriteExecInExpr ns localToId targets effToId expr =
  let
    ctx = { ns, localToId, targets }
    expr' = rewriteExpr ctx expr
  in
    { expr: expr', used: collectUsedInExpr effToId expr' }

rewriteExpr :: ExecCtx -> PhpExpr -> PhpExpr
rewriteExpr ctx expr = case isEffectExecCall expr of
  Just inner -> case matchEffectTargetCall ctx.ns ctx.localToId ctx.targets inner of
    Just { target, callArgs } ->
      PhpNamedCall target.effPhpName (map (rewriteExpr ctx) callArgs)
    Nothing ->
      mapChildren (rewriteExpr ctx) expr
  Nothing -> mapChildren (rewriteExpr ctx) expr

collectUsedInStmts :: Map String String -> Array PhpExpr -> Set String
collectUsedInStmts effToId = foldl (\acc s -> Set.union acc (collectUsedInExpr effToId s)) Set.empty

collectUsedInExpr :: Map String String -> PhpExpr -> Set String
collectUsedInExpr effToId expr =
  let
    fromChildren = foldl
      (\acc c -> Set.union acc (collectUsedInExpr effToId c))
      Set.empty
      (children expr)
  in
    case expr of
      PhpNamedCall name _ -> case Map.lookup name effToId of
        Just declId -> Set.insert declId fromChildren
        Nothing -> fromChildren
      _ -> fromChildren

type InlineCtx =
  { pfxTag :: String
  , inlineMap :: Map String InlineCandidate
  , usedVars :: Set String
  }

type InlineState = { stmts :: Array PhpExpr, nextId :: Int, remaining :: Int }

inlineLeafInStmts :: Map String InlineCandidate -> Array PhpExpr -> Array PhpExpr
inlineLeafInStmts = inlineLeafInStmtsWithPrefix "__ed_"

inlineLeafInStmtsWithPrefix
  :: String -> Map String InlineCandidate -> Array PhpExpr -> Array PhpExpr
inlineLeafInStmtsWithPrefix pfxTag inlineMap stmts =
  if Map.isEmpty inlineMap then stmts
  else
    let
      ctx = { pfxTag, inlineMap, usedVars: allMentionedVars stmts }
    in
      (inlineBlock ctx 0 Budget.effectDirectInlineMaxCalls stmts).stmts

inlineBlock :: InlineCtx -> Int -> Int -> Array PhpExpr -> InlineState
inlineBlock ctx startId startRem = foldl
  ( \acc stmt ->
      let
        step = inlineStmt ctx acc.nextId acc.remaining stmt
      in
        { stmts: acc.stmts <> step.stmts
        , nextId: step.nextId
        , remaining: step.remaining
        }
  )
  { stmts: [], nextId: startId, remaining: startRem }

inlineStmt :: InlineCtx -> Int -> Int -> PhpExpr -> InlineState
inlineStmt ctx nid rem stmt = case stmt of
  PhpAssign dest (PhpNamedCall effName args)
    | rem > 0
    , Just cand <- Map.lookup effName ctx.inlineMap
    , A.length args == A.length cand.params ->
        expandInline ctx nid rem cand args (\retExpr -> [ PhpAssign dest retExpr ])
  PhpReturn (PhpNamedCall effName args)
    | rem > 0
    , Just cand <- Map.lookup effName ctx.inlineMap
    , A.length args == A.length cand.params ->
        expandInline ctx nid rem cand args (\retExpr -> [ PhpReturn retExpr ])
  PhpNamedCall effName args
    | rem > 0
    , Just cand <- Map.lookup effName ctx.inlineMap
    , A.length args == A.length cand.params ->
        expandInline ctx nid rem cand args
          (\retExpr -> if isPureDiscardable retExpr then [] else [ retExpr ])
  PhpIf cond t e ->
    let
      rT = inlineBlock ctx nid rem t
      rE = inlineBlock ctx rT.nextId rT.remaining e
    in
      { stmts: [ PhpIf cond rT.stmts rE.stmts ], nextId: rE.nextId, remaining: rE.remaining }
  PhpWhile cond body ->
    let
      rB = inlineBlock ctx nid rem body
    in
      { stmts: [ PhpWhile cond rB.stmts ], nextId: rB.nextId, remaining: rB.remaining }
  PhpSwitch subj cases mbDef -> inlineSwitch ctx nid rem subj cases mbDef
  PhpTryCatch tb cv cb ->
    let
      rT = inlineBlock ctx nid rem tb
      rC = inlineBlock ctx rT.nextId rT.remaining cb
    in
      { stmts: [ PhpTryCatch rT.stmts cv rC.stmts ], nextId: rC.nextId, remaining: rC.remaining }
  other ->
    { stmts: [ inlineExprClosures ctx.pfxTag ctx.inlineMap other ], nextId: nid, remaining: rem }

inlineSwitch
  :: InlineCtx
  -> Int
  -> Int
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> InlineState
inlineSwitch ctx nid rem subj cases mbDef =
  let
    casesRes = foldl
      ( \acc c ->
          let
            r = inlineBlock ctx acc.nextId acc.remaining c.stmts
          in
            { cases: A.snoc acc.cases (c { stmts = r.stmts })
            , nextId: r.nextId
            , remaining: r.remaining
            }
      )
      { cases: [], nextId: nid, remaining: rem }
      cases
  in
    case mbDef of
      Nothing ->
        { stmts: [ PhpSwitch subj casesRes.cases Nothing ]
        , nextId: casesRes.nextId
        , remaining: casesRes.remaining
        }
      Just defStmts ->
        let
          rD = inlineBlock ctx casesRes.nextId casesRes.remaining defStmts
        in
          { stmts: [ PhpSwitch subj casesRes.cases (Just rD.stmts) ]
          , nextId: rD.nextId
          , remaining: rD.remaining
          }

inlineExprClosures :: String -> Map String InlineCandidate -> PhpExpr -> PhpExpr
inlineExprClosures pfxTag inlineMap = case _ of
  PhpFunction caps ps ret body ->
    PhpFunction caps ps ret (inlineLeafInStmtsWithPrefix pfxTag inlineMap body)
  PhpCompactFunction caps ps ret body ->
    PhpCompactFunction caps ps ret (inlineLeafInStmtsWithPrefix pfxTag inlineMap body)
  other -> mapChildren (inlineExprClosures pfxTag inlineMap) other

nextFreshId :: Set String -> String -> Int -> Int
nextFreshId used pfxTag n =
  let
    pat = Pattern (pfxTag <> show n <> "_")
  in
    if any (\v -> isJust (String.stripPrefix pat v)) used then nextFreshId used pfxTag (n + 1)
    else n

expandInline
  :: InlineCtx
  -> Int
  -> Int
  -> InlineCandidate
  -> Array PhpExpr
  -> (PhpExpr -> Array PhpExpr)
  -> InlineState
expandInline ctx nid rem cand args finish =
  let
    chosenId = nextFreshId ctx.usedVars ctx.pfxTag nid
    pfx = ctx.pfxTag <> show chosenId <> "_"
    bindArgs = A.zipWith (\p a -> PhpAssign (pfx <> p) a) cand.params args
    renamedPrefix = map (renameExpr pfx) cand.prefixStmts
    renamedRet = renameExpr pfx cand.returnExpr
  in
    { stmts: bindArgs <> renamedPrefix <> finish renamedRet
    , nextId: chosenId + 1
    , remaining: rem - 1
    }

renameExpr :: String -> PhpExpr -> PhpExpr
renameExpr pfx expr = case expr of
  PhpVar v -> PhpVar (pfx <> v)
  PhpAssign v rhs -> PhpAssign (pfx <> v) (renameExpr pfx rhs)
  PhpUnset v -> PhpUnset (pfx <> v)
  PhpLabel l -> PhpLabel (pfx <> l)
  PhpGoto l -> PhpGoto (pfx <> l)
  other -> mapChildren (renameExpr pfx) other
