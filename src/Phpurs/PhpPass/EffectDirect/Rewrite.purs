-- | Call-site rewriting and alpha-renaming leaf inliner for
-- | `Phpurs.PhpPass.EffectDirect`.
module Phpurs.PhpPass.EffectDirect.Rewrite
  ( inlineLeafInStmts
  , inlineLeafInStmtsWithPrefix
  , rewriteExecInExpr
  , rewriteExecInStmts
  ) where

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
import Phpurs.PhpAst (PhpExpr(..))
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

rewriteExecInStmts
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, used :: Set String }
rewriteExecInStmts ns localToId targets stmts =
  let
    ctx = { ns, localToId, targets }
    effToId = buildEffToId targets
    stmts' = map (rewriteExpr ctx) stmts
  in
    { stmts: stmts', used: collectUsedInStmts effToId stmts' }

rewriteExecInExpr
  :: Array String
  -> Map String String
  -> Map String EffectTarget
  -> PhpExpr
  -> { expr :: PhpExpr, used :: Set String }
rewriteExecInExpr ns localToId targets expr =
  let
    ctx = { ns, localToId, targets }
    effToId = buildEffToId targets
    expr' = rewriteExpr ctx expr
  in
    { expr: expr', used: collectUsedInExpr effToId expr' }

buildEffToId :: Map String EffectTarget -> Map String String
buildEffToId targets = Map.fromFoldable
  ( map (\(Tuple declId t) -> Tuple t.effPhpName declId)
      (Map.toUnfoldable targets :: Array (Tuple String EffectTarget))
  )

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

type InlineState = { stmts :: Array PhpExpr, nextId :: Int, remaining :: Int }

inlineLeafInStmts :: Map String InlineCandidate -> Array PhpExpr -> Array PhpExpr
inlineLeafInStmts = inlineLeafInStmtsWithPrefix "__ed_"

inlineLeafInStmtsWithPrefix
  :: String -> Map String InlineCandidate -> Array PhpExpr -> Array PhpExpr
inlineLeafInStmtsWithPrefix pfxTag inlineMap stmts =
  if Map.isEmpty inlineMap then stmts
  else (inlineBlock pfxTag inlineMap 0 Budget.effectDirectInlineMaxCalls stmts).stmts

inlineBlock
  :: String -> Map String InlineCandidate -> Int -> Int -> Array PhpExpr -> InlineState
inlineBlock pfxTag inlineMap startId startRem = foldl
  ( \acc stmt ->
      let
        step = inlineStmt pfxTag inlineMap acc.nextId acc.remaining stmt
      in
        { stmts: acc.stmts <> step.stmts
        , nextId: step.nextId
        , remaining: step.remaining
        }
  )
  { stmts: [], nextId: startId, remaining: startRem }

inlineStmt :: String -> Map String InlineCandidate -> Int -> Int -> PhpExpr -> InlineState
inlineStmt pfxTag inlineMap nid rem stmt = case stmt of
  PhpAssign dest (PhpNamedCall effName args)
    | rem > 0
    , Just cand <- Map.lookup effName inlineMap
    , A.length args == A.length cand.params ->
        expandInline pfxTag nid rem cand args (\retExpr -> [ PhpAssign dest retExpr ])
  PhpReturn (PhpNamedCall effName args)
    | rem > 0
    , Just cand <- Map.lookup effName inlineMap
    , A.length args == A.length cand.params ->
        expandInline pfxTag nid rem cand args (\retExpr -> [ PhpReturn retExpr ])
  PhpNamedCall effName args
    | rem > 0
    , Just cand <- Map.lookup effName inlineMap
    , A.length args == A.length cand.params ->
        expandInline pfxTag nid rem cand args
          (\retExpr -> if isPureDiscardable retExpr then [] else [ retExpr ])
  PhpIf cond t e ->
    let
      rT = inlineBlock pfxTag inlineMap nid rem t
      rE = inlineBlock pfxTag inlineMap rT.nextId rT.remaining e
    in
      { stmts: [ PhpIf cond rT.stmts rE.stmts ], nextId: rE.nextId, remaining: rE.remaining }
  PhpWhile cond body ->
    let
      rB = inlineBlock pfxTag inlineMap nid rem body
    in
      { stmts: [ PhpWhile cond rB.stmts ], nextId: rB.nextId, remaining: rB.remaining }
  PhpTryCatch tb cv cb ->
    let
      rT = inlineBlock pfxTag inlineMap nid rem tb
      rC = inlineBlock pfxTag inlineMap rT.nextId rT.remaining cb
    in
      { stmts: [ PhpTryCatch rT.stmts cv rC.stmts ], nextId: rC.nextId, remaining: rC.remaining }
  PhpAssign v rhs ->
    { stmts: [ PhpAssign v (inlineExprClosures pfxTag inlineMap rhs) ]
    , nextId: nid
    , remaining: rem
    }
  PhpReturn rhs ->
    { stmts: [ PhpReturn (inlineExprClosures pfxTag inlineMap rhs) ]
    , nextId: nid
    , remaining: rem
    }
  other ->
    { stmts: [ inlineExprClosures pfxTag inlineMap other ], nextId: nid, remaining: rem }

inlineExprClosures :: String -> Map String InlineCandidate -> PhpExpr -> PhpExpr
inlineExprClosures pfxTag inlineMap = case _ of
  PhpFunction caps ps ret body ->
    PhpFunction caps ps ret (inlineLeafInStmtsWithPrefix pfxTag inlineMap body)
  PhpCompactFunction caps ps ret body ->
    PhpCompactFunction caps ps ret (inlineLeafInStmtsWithPrefix pfxTag inlineMap body)
  other -> mapChildren (inlineExprClosures pfxTag inlineMap) other

expandInline
  :: String
  -> Int
  -> Int
  -> InlineCandidate
  -> Array PhpExpr
  -> (PhpExpr -> Array PhpExpr)
  -> InlineState
expandInline pfxTag nid rem cand args finish =
  let
    pfx = pfxTag <> show nid <> "_"
    bindArgs = A.zipWith (\p a -> PhpAssign (pfx <> p) a) cand.params args
    renamedPrefix = map (renameExpr pfx) cand.prefixStmts
    renamedRet = renameExpr pfx cand.returnExpr
  in
    { stmts: bindArgs <> renamedPrefix <> finish renamedRet
    , nextId: nid + 1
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
