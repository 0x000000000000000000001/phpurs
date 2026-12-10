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
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , bounded
  , collectFlatApps
  , isQualVar
  , peel
  , require
  , typed
  )
import Phpurs.TastPass.ListFusion.Emit (makeAscFilteredLoopWorker, makeRangeLoopWorker)
import Phpurs.TastPass.ListFusion.Layout
  ( FoldCombiner(..)
  , bLvl
  , collectAbs
  , isPurePredOp
  , loopFamily
  , matchCombiner
  , sieveFamily
  )
import PureScript.Backend.Optimizer.CoreFn
  ( ExprType(..)
  , Ident
  , Literal(..)
  , ModuleName
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

type ArrayRangeFusion =
  { worker :: Ident -> NeutralExpr
  , callExpr :: Ident -> NeutralExpr
  }

collectAnyCall :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectAnyCall expr = case peel expr of
  UncurriedApp fn args -> Tuple fn args
  App _ _ -> collectFlatApps expr
  _ -> Tuple expr []

-- | `Data.Array.rangeImpl :: Fn2 Int Int (Array Int)` and `Int -> Int -> Int`
-- | combiners already guarantee `Int` types even when `UncurriedApp` omits
-- | per-argument `Typed Int` wrappers.
isLocalOrInt :: Set Binder -> NeutralExpr -> Boolean
isLocalOrInt available e = case peel e of
  Local ident l -> Set.member (Tuple ident l) available
  Lit (LitInt _) -> true
  _ -> false

matchRangeImpl :: Set Binder -> NeutralExpr -> Maybe { lo :: NeutralExpr, hi :: NeutralExpr }
matchRangeImpl locals expr = case collectAnyCall expr of
  Tuple fn [ lo, hi ] | isQualVar "Data.Array" "rangeImpl" fn -> do
    require (isLocalOrInt locals lo && isLocalOrInt locals hi)
    pure { lo, hi }
  _ -> Nothing

matchFilterRange
  :: Set Binder
  -> NeutralExpr
  -> Maybe { elemLvl :: Level, predExpr :: NeutralExpr, lo :: NeutralExpr, hi :: NeutralExpr }
matchFilterRange locals expr = case collectAnyCall expr of
  Tuple fn [ predFn, src ] | isQualVar "Data.Array" "filterImpl" fn -> do
    require (bounded Budget.inputNodes predFn)
    let abs = collectAbs predFn
    case abs.params of
      [ p ] -> do
        let elemLvl = bLvl p
        require (isClosedPurePred elemLvl abs.body)
        { lo, hi } <- matchRangeImpl locals src
        pure { elemLvl, predExpr: abs.body, lo, hi }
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
    PrimOp (Op2 op a b) -> isPurePredOp Set.empty op b && go a && go b
    _ -> false

-- | Skip re-scanning calls already wrapped in a guarded fusion worker.
isAlreadyGuardedWorker :: ModuleName -> NeutralExpr -> Boolean
isAlreadyGuardedWorker mn expr = case peel expr of
  Branch branches _ | NEA.length branches == 1 ->
    let
      Pair _ arm = NEA.head branches
      Tuple callFn _ = collectFlatApps arm
    in
      case peel callFn of
        Var (Qualified (Just qm) qi) ->
          qm == mn
            &&
              ( isJust (String.stripPrefix (Pattern sieveFamily) (unwrap qi))
                  || isJust (String.stripPrefix (Pattern loopFamily) (unwrap qi))
              )
        _ -> false
  _ -> false

-- | Guard `lo <= hi` so ascending `Data.Array.rangeImpl lo hi` runs in a
-- | zero-allocation loop while descending `lo > hi` falls back cleanly.
makeGuardedCall
  :: ModuleName
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> Ident
  -> NeutralExpr
makeGuardedCall modName lo hi seed origExpr wName =
  typed Int
    ( NeutralExpr
        ( Branch
            (NEA.singleton (Pair (NeutralExpr (PrimOp (Op2 (OpIntOrd OpLte) lo hi))) fast))
            origExpr
        )
    )
  where
  fast = typed Int
    ( NeutralExpr
        (App (NeutralExpr (Var (Qualified (Just modName) wName))) (NEA.cons' hi [ lo, seed ]))
    )

-- | Match `Data.Foldable.foldlArray combiner seed (optional filterImpl pred (rangeImpl lo hi))`.
tryFuseArrayRange :: ModuleName -> Set Binder -> NeutralExpr -> Maybe ArrayRangeFusion
tryFuseArrayRange modName locals expr = case collectAnyCall expr of
  Tuple fn [ cb, seed, src ] | isQualVar "Data.Foldable" "foldlArray" fn -> do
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
          , callExpr: makeGuardedCall modName lo hi seed expr
          }
      Nothing -> case matchRangeImpl locals src of
        Just { lo, hi } ->
          Just
            { worker: \wName -> makeRangeLoopWorker (Qualified (Just modName) wName)
                comb.accLvl
                comb.elemLvl
                comb.stepBody
            , callExpr: makeGuardedCall modName lo hi seed expr
            }
        Nothing -> Nothing
  _ -> Nothing
