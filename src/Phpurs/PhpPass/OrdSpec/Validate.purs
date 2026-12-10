-- | Comparator-use validation and peer-call scanning for `OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Validate
  ( hasDirectOrdUse
  , isValidComparatorParam
  , isValidComparatorStmts
  , peerCallsOf
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (stripRef)
import Phpurs.PhpAst.Traversal (localChildren)
import Phpurs.PhpPass.OrdSpec.Support
  ( FnInfo
  , SpecTarget
  , countAssignsInStmts
  , countMentionsInStmts
  , countValidOrdTestsInStmts
  , dropAt
  , isCapturedInStmts
  , isOrdClass
  , isPureRepeatable
  , matchCall2
  , matchPeerCall
  , mentionsVarInExpr
  )

type ValidateCtx =
  { ns :: Array String
  , localToId :: Map String String
  , fnMap :: Map String FnInfo
  , cands :: Map String (Set Int)
  , fullBody :: Array PhpExpr
  , cVar :: String
  }

-- | Check whether every occurrence of `cVar` in `fn.body` is a valid Ordering
-- | comparison or a forwarding call to a candidate peer in `cands`.
isValidComparatorParam
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String (Set Int)
  -> FnInfo
  -> String
  -> Boolean
isValidComparatorParam ns localToId fnMap cands fn cVar =
  isValidComparatorStmts ns localToId fnMap cands cVar fn.body

isValidComparatorStmts
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String (Set Int)
  -> String
  -> Array PhpExpr
  -> Boolean
isValidComparatorStmts ns localToId fnMap cands cVar stmts =
  checkBlock { ns, localToId, fnMap, cands, fullBody: stmts, cVar } stmts

checkBlock :: ValidateCtx -> Array PhpExpr -> Boolean
checkBlock ctx stmts = go 0
  where
  len = A.length stmts
  go i
    | i >= len = true
    | otherwise = case A.index stmts i of
        Nothing -> true
        Just stmt -> case stmt of
          PhpAssign ordVar rhs | Just { a, b } <- matchCall2 ctx.cVar rhs ->
            checkOrdAssign ctx ordVar a b (A.drop (i + 1) stmts)
          _ -> checkStmt ctx stmt && go (i + 1)

checkOrdAssign :: ValidateCtx -> String -> PhpExpr -> PhpExpr -> Array PhpExpr -> Boolean
checkOrdAssign ctx ordVar a b rest =
  ordVar /= ctx.cVar
    && not (mentionsVarInExpr ctx.cVar a)
    && not (mentionsVarInExpr ctx.cVar b)
    && not (mentionsVarInExpr ordVar a)
    && not (mentionsVarInExpr ordVar b)
    && countAssignsInStmts ordVar ctx.fullBody == 1
    && not (isCapturedInStmts ordVar ctx.fullBody)
    && countMentionsInStmts ordVar ctx.fullBody == countValidOrdTestsInStmts ordVar rest
    && checkBlock ctx rest

checkStmt :: ValidateCtx -> PhpExpr -> Boolean
checkStmt ctx = case _ of
  PhpIf cond t e -> checkExpr ctx cond && checkBlock ctx t && checkBlock ctx e
  PhpWhile cond b -> checkExpr ctx cond && checkBlock ctx b
  PhpSwitch subj cases def ->
    checkExpr ctx subj
      && all (\c -> all (checkExpr ctx) c.matchCases && checkBlock ctx c.stmts) cases
      && case def of
        Just d -> checkBlock ctx d
        Nothing -> true
  other -> checkExpr ctx other

checkExpr :: ValidateCtx -> PhpExpr -> Boolean
checkExpr ctx expr = case expr of
  PhpVar v -> v /= ctx.cVar
  PhpUnaryOp "!" (PhpInstanceOf inner cls)
    | isOrdClass cls
    , Just { a, b } <- matchCall2 ctx.cVar inner ->
        isPureRepeatable a && isPureRepeatable b
          && not (mentionsVarInExpr ctx.cVar a)
          && not (mentionsVarInExpr ctx.cVar b)
  PhpInstanceOf inner cls
    | isOrdClass cls
    , Just { a, b } <- matchCall2 ctx.cVar inner ->
        -- Both `OrdPrim` (for GT) and `OrdPair` (for LT/EQ/GT) evaluate `a`
        -- and `b` multiple times, so both operands must be pure and repeatable.
        isPureRepeatable a && isPureRepeatable b
          && not (mentionsVarInExpr ctx.cVar a)
          && not (mentionsVarInExpr ctx.cVar b)
  -- PHP closures have isolated local scopes: `ctx.cVar` is only visible inside
  -- if explicitly listed in `caps`, so rejecting captures protects shadowed params.
  PhpFunction caps _ _ _ -> not (any (\c -> stripRef c == ctx.cVar) caps)
  PhpCompactFunction caps _ _ _ -> not (any (\c -> stripRef c == ctx.cVar) caps)
  PhpCall _ _ -> case matchPeerCall ctx.ns ctx.localToId expr of
    Just { targetId, args }
      | Just targetFn <- Map.lookup targetId ctx.fnMap
      , A.length args == A.length targetFn.args
      , Just validIdxs <- Map.lookup targetId ctx.cands
      , Just argIdx <- findSoleVarArg ctx.cVar args
      , Set.member argIdx validIdxs ->
          all (checkExpr ctx) (dropAt argIdx args)
    _ -> all (checkExpr ctx) (localChildren expr)
  other -> all (checkExpr ctx) (localChildren other)

-- | Find the unique index where `args[i] == PhpVar cVar`, if `cVar` does not
-- | appear anywhere in any other argument.
findSoleVarArg :: String -> Array PhpExpr -> Maybe Int
findSoleVarArg cVar args =
  let
    matches = A.mapMaybe identity
      (A.mapWithIndex (\i e -> if e == PhpVar cVar then Just i else Nothing) args)
  in
    case matches of
      [ idx ] | all (\e -> not (mentionsVarInExpr cVar e)) (dropAt idx args) -> Just idx
      _ -> Nothing

peerCallsOf
  :: Array String
  -> Map String String
  -> Map String SpecTarget
  -> String
  -> Array PhpExpr
  -> Set String
peerCallsOf ns localToId specMap cVar = foldl (\acc s -> Set.union acc (goExpr s)) Set.empty
  where
  goExpr expr = case expr of
    PhpCall _ _ ->
      let
        here = case matchPeerCall ns localToId expr of
          Just { targetId, args }
            | Just t <- Map.lookup targetId specMap
            , A.length args == t.arity
            , A.index args t.paramIdx == Just (PhpVar cVar) -> Set.singleton targetId
          _ -> Set.empty
      in
        foldl (\acc c -> Set.union acc (goExpr c)) here (localChildren expr)
    other -> foldl (\acc c -> Set.union acc (goExpr c)) Set.empty (localChildren other)

hasDirectOrdUse :: String -> Array PhpExpr -> Boolean
hasDirectOrdUse cVar = any goStmt
  where
  goStmt = case _ of
    PhpAssign _ rhs | Just _ <- matchCall2 cVar rhs -> true
    PhpIf cond t e -> goExpr cond || any goStmt t || any goStmt e
    PhpWhile cond b -> goExpr cond || any goStmt b
    PhpSwitch subj cases def ->
      goExpr subj
        || any (\c -> any goExpr c.matchCases || any goStmt c.stmts) cases
        || case def of
          Just d -> any goStmt d
          Nothing -> false
    other -> goExpr other

  goExpr = case _ of
    PhpInstanceOf inner cls | isOrdClass cls, Just _ <- matchCall2 cVar inner -> true
    PhpUnaryOp "!" (PhpInstanceOf inner cls) | isOrdClass cls, Just _ <- matchCall2 cVar inner ->
      true
    other -> any goExpr (localChildren other)
