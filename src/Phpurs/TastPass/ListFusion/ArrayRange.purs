-- | Fusion of `Data.Foldable.foldlArray` over `Data.Array.filterImpl` and
-- | `Data.Array.rangeImpl` into guarded zero-allocation scalar TCO loops.
module Phpurs.TastPass.ListFusion.ArrayRange
  ( ArrayRangeFusion
  , isAlreadyGuardedWorker
  , tryFuseArrayRange
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..), isJust)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (bounded, integer, peel, require, typed)
import Phpurs.TastPass.ListFusion.Emit (makeAscFilteredLoopWorker, makeRangeLoopWorker)
import Phpurs.TastPass.ListFusion.Layout
  ( Binder
  , FoldCombiner(..)
  , bLvl
  , collectAbs
  , collectApp
  , matchCombiner
  )
import PureScript.Backend.Optimizer.CoreFn
  ( ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Qualified(..)
  )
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

type ArrayRangeFusion =
  { worker :: Ident -> NeutralExpr
  , callExpr :: Ident -> NeutralExpr
  }

collectAnyCall :: NeutralExpr -> { fn :: NeutralExpr, args :: Array NeutralExpr }
collectAnyCall expr = case peel expr of
  UncurriedApp fn args -> { fn, args }
  App _ _ -> collectApp expr
  _ -> { fn: expr, args: [] }

isQual :: String -> String -> NeutralExpr -> Boolean
isQual mn ident e = case peel e of
  Var (Qualified (Just (ModuleName m)) (Ident i)) -> m == mn && i == ident
  _ -> false

-- | `Data.Array.rangeImpl :: Fn2 Int Int (Array Int)` and `Int -> Int -> Int`
-- | combiners already guarantee `Int` types even when `UncurriedApp` omits
-- | per-argument `Typed Int` wrappers.
isLocalOrInt :: Set Binder -> NeutralExpr -> Boolean
isLocalOrInt available e = case peel e of
  Local ident l -> Set.member (Tuple ident l) available
  Lit _ -> integer e /= Nothing
  _ -> false

matchRangeImpl :: Set Binder -> NeutralExpr -> Maybe { lo :: NeutralExpr, hi :: NeutralExpr }
matchRangeImpl locals expr =
  let
    call = collectAnyCall expr
  in
    case call.args of
      [ lo, hi ] | isQual "Data.Array" "rangeImpl" call.fn -> do
        require (isLocalOrInt locals lo && isLocalOrInt locals hi)
        pure { lo, hi }
      _ -> Nothing

matchFilterRange
  :: Set Binder
  -> NeutralExpr
  -> Maybe { elemLvl :: Level, predExpr :: NeutralExpr, lo :: NeutralExpr, hi :: NeutralExpr }
matchFilterRange locals expr =
  let
    call = collectAnyCall expr
  in
    case call.args of
      [ predFn, src ] | isQual "Data.Array" "filterImpl" call.fn -> do
        require (bounded Budget.inputNodes predFn)
        let fn = collectAbs predFn
        case fn.params of
          [ p ] -> do
            let elemLvl = bLvl p
            require (isClosedPurePred elemLvl fn.body)
            { lo, hi } <- matchRangeImpl locals src
            pure { elemLvl, predExpr: fn.body, lo, hi }
          _ -> Nothing
      _ -> Nothing

isClosedPurePred :: Level -> NeutralExpr -> Boolean
isClosedPurePred elemLvl = go
  where
  go e = case peel e of
    Lit (LitInt _) -> true
    Lit (LitBoolean _) -> true
    Local _ l -> l == elemLvl
    PrimOp (Op1 OpBooleanNot a) -> go a
    PrimOp (Op2 op a b) -> isPureOp op b && go a && go b
    _ -> false
  isPureOp op rhs = case op of
    OpIntOrd _ -> true
    OpBooleanAnd -> true
    OpBooleanOr -> true
    OpIntBitAnd -> true
    OpIntNum OpAdd -> true
    OpIntNum OpSubtract -> true
    OpIntNum OpMultiply -> true
    OpIntNum OpMod -> case integer rhs of
      Just k -> k /= 0
      Nothing -> false
    _ -> false

-- | Skip re-scanning calls already wrapped in a guarded fusion worker.
isAlreadyGuardedWorker :: ModuleName -> NeutralExpr -> Boolean
isAlreadyGuardedWorker mn expr = case peel expr of
  Branch branches _ | NEA.length branches == 1 ->
    let
      Pair _ arm = NEA.head branches
      call = collectApp arm
    in
      case peel call.fn of
        Var (Qualified (Just qm) qi) ->
          qm == mn
            &&
              ( isJust (String.stripPrefix (Pattern "__phpurs_sieve_") (unwrap qi))
                  || isJust (String.stripPrefix (Pattern "__phpurs_lf_") (unwrap qi))
              )
        _ -> false
  _ -> false

-- | Guard `lo <= hi` so ascending `Data.Array.rangeImpl lo hi` runs in a
-- | zero-allocation loop while descending `lo > hi` falls back cleanly.
guardAsc :: NeutralExpr -> NeutralExpr -> NeutralExpr -> NeutralExpr -> NeutralExpr
guardAsc lo hi fastCall origExpr =
  typed Int
    ( NeutralExpr
        ( Branch
            (NEA.singleton (Pair (NeutralExpr (PrimOp (Op2 (OpIntOrd OpLte) lo hi))) fastCall))
            origExpr
        )
    )

-- | Match `Data.Foldable.foldlArray combiner seed (optional filterImpl pred (rangeImpl lo hi))`.
tryFuseArrayRange :: ModuleName -> Set Binder -> NeutralExpr -> Maybe ArrayRangeFusion
tryFuseArrayRange modName locals expr =
  let
    call = collectAnyCall expr
  in
    case call.args of
      [ cb, seed, src ] | isQual "Data.Foldable" "foldlArray" call.fn -> do
        FoldCombiner comb <- matchCombiner cb
        require (isLocalOrInt locals seed)
        case matchFilterRange locals src of
          Just { elemLvl, predExpr, lo, hi } ->
            Just
              { worker: \wName -> makeAscFilteredLoopWorker (Qualified (Just modName) wName)
                  elemLvl
                  predExpr
                  comb.accLvl
                  comb.elemLvl
                  comb.stepBody
              , callExpr: \wName ->
                  let
                    fast = typed Int
                      ( NeutralExpr
                          ( App (NeutralExpr (Var (Qualified (Just modName) wName)))
                              (NEA.cons' hi [ lo, seed ])
                          )
                      )
                  in
                    guardAsc lo hi fast expr
              }
          Nothing -> case matchRangeImpl locals src of
            Just { lo, hi } ->
              Just
                { worker: \wName -> makeRangeLoopWorker (Qualified (Just modName) wName)
                    comb.accLvl
                    comb.elemLvl
                    comb.stepBody
                , callExpr: \wName ->
                    let
                      fast = typed Int
                        ( NeutralExpr
                            ( App (NeutralExpr (Var (Qualified (Just modName) wName)))
                                (NEA.cons' hi [ lo, seed ])
                            )
                        )
                    in
                      guardAsc lo hi fast expr
                }
            Nothing -> Nothing
      _ -> Nothing
