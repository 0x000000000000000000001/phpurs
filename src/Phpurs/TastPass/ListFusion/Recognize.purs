-- | Recurrence recognizers for `Phpurs.TastPass.ListFusion`: descending integer
-- | range producers, reversing/stable filters, and direct folds.
module Phpurs.TastPass.ListFusion.Recognize
  ( DirectFoldProof
  , FilterProof
  , RangeProof
  , proveDirectFold
  , proveFilter
  , proveRange
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( bounded
  , collectFlatApps
  , distinct
  , integer
  , local
  , peel
  , require
  )
import Phpurs.TastPass.ListFusion.Layout
  ( ListLayout
  , bLvl
  , collectAbs
  , isField
  , isNilExpr
  , isPurePredOp
  , isSimpleAdd
  , matchConsExpr
  , matchListBranch
  )
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

type RangeProof = { layout :: ListLayout, loExpr :: NeutralExpr, currFirst :: Boolean }

type FilterProof =
  { layout :: ListLayout
  , elemLvl :: Level
  , predExpr :: NeutralExpr
  , stable :: Boolean
  }

type DirectFoldProof =
  { layout :: ListLayout
  , accLvl :: Level
  , elemLvl :: Level
  , stepBody :: NeutralExpr
  , isPureIntAdd :: Boolean
  }

-- | Match descending range: `go curr acc = if curr < lo then acc else go (curr - 1) (Cons curr acc)`.
proveRange :: Array ListLayout -> Level -> NeutralExpr -> Maybe RangeProof
proveRange layouts selfLvl expr = do
  require (bounded Budget.proofNodes expr)
  let fn = collectAbs expr
  case fn.params of
    [ p0, p1 ] | distinct [ selfLvl, bLvl p0, bLvl p1 ] ->
      A.findMap
        ( \layout -> case matchRangeBody layout selfLvl (bLvl p0) (bLvl p1) true fn.body of
            Just r -> Just r
            Nothing -> matchRangeBody layout selfLvl (bLvl p1) (bLvl p0) false fn.body
        )
        layouts
    _ -> Nothing

matchRangeBody
  :: ListLayout -> Level -> Level -> Level -> Boolean -> NeutralExpr -> Maybe RangeProof
matchRangeBody layout selfLvl currLvl accLvl currFirst body = case peel body of
  Branch branches fallback | NEA.length branches == 1 -> do
    let Pair cond base = NEA.head branches
    require (local accLvl base)
    loExpr <- matchLtCond currLvl cond
    let Tuple callFn callArgs = collectFlatApps fallback
    require (local selfLvl callFn)
    case callArgs of
      [ a0, a1 ] -> do
        let Tuple nextCurr nextAcc = if currFirst then Tuple a0 a1 else Tuple a1 a0
        require (isDecOne currLvl nextCurr)
        cons <- matchConsExpr layout nextAcc
        require (local currLvl cons.head && local accLvl cons.tail)
        pure { layout, loExpr, currFirst }
      _ -> Nothing
  _ -> Nothing

matchLtCond :: Level -> NeutralExpr -> Maybe NeutralExpr
matchLtCond currLvl expr = case peel expr of
  PrimOp (Op2 (OpIntOrd OpLt) a b) | local currLvl a && isSimpleBound currLvl b -> Just b
  PrimOp (Op2 (OpIntOrd OpGt) a b) | local currLvl b && isSimpleBound currLvl a -> Just a
  _ -> Nothing

isSimpleBound :: Level -> NeutralExpr -> Boolean
isSimpleBound currLvl e = case peel e of
  Lit (LitInt _) -> true
  Local _ l -> l /= currLvl
  _ -> false

isDecOne :: Level -> NeutralExpr -> Boolean
isDecOne currLvl e = case peel e of
  PrimOp (Op2 (OpIntNum OpSubtract) a b) -> local currLvl a && integer b == Just 1
  PrimOp (Op2 (OpIntNum OpAdd) a b) -> local currLvl a && integer b == Just (-1)
  _ -> false

isReverseLetRec :: ListLayout -> Level -> NeutralExpr -> Boolean
isReverseLetRec layout selfLvl expr = case collectAbs expr of
  { params: [ p0, p1 ], body } | distinct [ selfLvl, bLvl p0, bLvl p1 ] ->
    let
      listLvl = bLvl p0
      accLvl = bLvl p1
    in
      case matchListBranch layout listLvl body of
        Just { nilArm, consArm } | local accLvl nilArm ->
          let
            Tuple callFn callArgs = collectFlatApps consArm
          in
            local selfLvl callFn && case callArgs of
              [ a0, a1 ] ->
                isField layout listLvl layout.tail a0 && case matchConsExpr layout a1 of
                  Just c -> isField layout listLvl layout.head c.head && local accLvl c.tail
                  Nothing -> false
              _ -> false
        _ -> false
  _ -> false

proveFilter :: Array ListLayout -> Set Level -> Level -> NeutralExpr -> Maybe FilterProof
proveFilter layouts envLvls selfLvl expr = do
  require (bounded Budget.proofNodes expr)
  let fn = collectAbs expr
  case fn.params of
    [ p0, p1 ] | distinct [ selfLvl, bLvl p0, bLvl p1 ] ->
      A.findMap
        (\layout -> matchFilterBody layout envLvls selfLvl (bLvl p0) (bLvl p1) fn.body)
        layouts
    _ -> Nothing

matchFilterBody
  :: ListLayout
  -> Set Level
  -> Level
  -> Level
  -> Level
  -> NeutralExpr
  -> Maybe FilterProof
matchFilterBody layout envLvls selfLvl listLvl accLvl body = do
  { nilArm, consArm } <- matchListBranch layout listLvl body
  stable <-
    if local accLvl nilArm then Just false
    else if isStableRevCall layout accLvl nilArm then Just true
    else Nothing
  matchFilterCons layout envLvls selfLvl listLvl accLvl stable consArm

isStableRevCall :: ListLayout -> Level -> NeutralExpr -> Boolean
isStableRevCall layout accLvl expr = case peel expr of
  LetRec revLvl binds inner -> case NEA.toArray binds of
    [ Tuple _ revFn ] | isReverseLetRec layout revLvl revFn ->
      let
        Tuple callFn callArgs = collectFlatApps inner
      in
        local revLvl callFn && case callArgs of
          [ a0, a1 ] -> local accLvl a0 && isNilExpr layout a1
          _ -> false
    _ -> false
  _ -> false

matchFilterCons
  :: ListLayout
  -> Set Level
  -> Level
  -> Level
  -> Level
  -> Boolean
  -> NeutralExpr
  -> Maybe FilterProof
matchFilterCons layout envLvls selfLvl listLvl accLvl stable consArm =
  case peel consArm of
    Branch branches fallback | NEA.length branches == 1 -> do
      let Pair cond armA = NEA.head branches
      negatePred <-
        if isKeepCall armA && isSkipCall fallback then Just false
        else if isSkipCall armA && isKeepCall fallback then Just true
        else Nothing
      rawPred <- extractPurePred layout listLvl envLvls cond
      let
        predExpr =
          if negatePred then NeutralExpr (PrimOp (Op1 OpBooleanNot rawPred))
          else rawPred
      pure { layout, elemLvl: listLvl, predExpr, stable }
    _ -> Nothing
  where
  isKeepCall e =
    let
      Tuple callFn callArgs = collectFlatApps e
    in
      local selfLvl callFn && case callArgs of
        [ a0, a1 ] ->
          isField layout listLvl layout.tail a0 && case matchConsExpr layout a1 of
            Just c -> isField layout listLvl layout.head c.head && local accLvl c.tail
            Nothing -> false
        _ -> false
  isSkipCall e =
    let
      Tuple callFn callArgs = collectFlatApps e
    in
      local selfLvl callFn && case callArgs of
        [ a0, a1 ] -> isField layout listLvl layout.tail a0 && local accLvl a1
        _ -> false

extractPurePred :: ListLayout -> Level -> Set Level -> NeutralExpr -> Maybe NeutralExpr
extractPurePred layout listLvl envLvls = go
  where
  go expr
    | isField layout listLvl layout.head expr = Just (NeutralExpr (Local Nothing listLvl))
    | otherwise = case peel expr of
        Lit (LitInt _) -> Just expr
        Lit (LitBoolean _) -> Just expr
        Local _ l | Set.member l envLvls -> Just expr
        PrimOp (Op1 OpBooleanNot a) ->
          (\a' -> NeutralExpr (PrimOp (Op1 OpBooleanNot a'))) <$> go a
        PrimOp (Op2 op a b) | isPurePredOp envLvls op b ->
          (\a' b' -> NeutralExpr (PrimOp (Op2 op a' b'))) <$> go a <*> go b
        _ -> Nothing

proveDirectFold :: Array ListLayout -> Level -> NeutralExpr -> Maybe DirectFoldProof
proveDirectFold layouts selfLvl expr = do
  require (bounded Budget.proofNodes expr)
  let fn = collectAbs expr
  case fn.params of
    [ p0, p1 ] | distinct [ selfLvl, bLvl p0, bLvl p1 ] ->
      A.findMap
        (\layout -> matchDirectFoldBody layout selfLvl (bLvl p0) (bLvl p1) fn.body)
        layouts
    _ -> Nothing

matchDirectFoldBody
  :: ListLayout -> Level -> Level -> Level -> NeutralExpr -> Maybe DirectFoldProof
matchDirectFoldBody layout selfLvl listLvl accLvl body = do
  { nilArm, consArm } <- matchListBranch layout listLvl body
  require (local accLvl nilArm)
  let Tuple callFn callArgs = collectFlatApps consArm
  require (local selfLvl callFn)
  case callArgs of
    [ a0, a1 ] | isField layout listLvl layout.tail a0 -> do
      stepBody <- extractPureStep layout listLvl accLvl a1
      pure
        { layout
        , accLvl
        , elemLvl: listLvl
        , stepBody
        , isPureIntAdd: isSimpleAdd accLvl listLvl stepBody
        }
    _ -> Nothing

extractPureStep :: ListLayout -> Level -> Level -> NeutralExpr -> Maybe NeutralExpr
extractPureStep layout listLvl accLvl = go
  where
  go expr
    | isField layout listLvl layout.head expr = Just (NeutralExpr (Local Nothing listLvl))
    | otherwise = case peel expr of
        Lit (LitInt _) -> Just expr
        Local _ l | l == accLvl -> Just expr
        PrimOp (Op2 (OpIntNum op) a b)
          | op == OpAdd || op == OpSubtract || op == OpMultiply ->
              (\a' b' -> NeutralExpr (PrimOp (Op2 (OpIntNum op) a' b'))) <$> go a <*> go b
        _ -> Nothing
