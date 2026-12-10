-- | Trichotomy branch folding for total-order primitive comparisons
-- | (`Int`, `String`, `Char`, `Boolean`; excludes `Number` because `NaN`
-- | violates trichotomy).
module Phpurs.TastPass.Simplify.Trichotomy (tryFoldTrichotomyBranch) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Phpurs.TastPass.Common.NeutralExpr (peel)
import Phpurs.TastPass.Simplify.Support (samePurePath)
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Pair(..)
  )

data TotalOrdKind = TOInt | TOString | TOChar | TOBoolean

derive instance Eq TotalOrdKind

totalOrdOp :: TotalOrdKind -> BackendOperatorOrd -> BackendOperator2
totalOrdOp = case _ of
  TOInt -> OpIntOrd
  TOString -> OpStringOrd
  TOChar -> OpCharOrd
  TOBoolean -> OpBooleanOrd

matchTotalOrdCond
  :: NeutralExpr
  -> Maybe
       { kind :: TotalOrdKind
       , ord :: BackendOperatorOrd
       , left :: NeutralExpr
       , right :: NeutralExpr
       }
matchTotalOrdCond cond = case peel cond of
  PrimOp (Op2 op left right)
    | isPureAtom left && isPureAtom right -> case op of
        OpIntOrd o | isStrictTrichotomy o -> Just { kind: TOInt, ord: o, left, right }
        OpStringOrd o | isStrictTrichotomy o -> Just { kind: TOString, ord: o, left, right }
        OpCharOrd o | isStrictTrichotomy o -> Just { kind: TOChar, ord: o, left, right }
        OpBooleanOrd o | isStrictTrichotomy o -> Just { kind: TOBoolean, ord: o, left, right }
        _ -> Nothing
  _ -> Nothing
  where
  isStrictTrichotomy = case _ of
    OpLt -> true
    OpEq -> true
    OpGt -> true
    _ -> false

isPureAtom :: NeutralExpr -> Boolean
isPureAtom e = case peel e of
  Local _ _ -> true
  Lit (LitInt _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Accessor base (GetProp _) -> isPureAtom base
  Accessor base (GetCtorField _ _ _ _ _ _) -> isPureAtom base
  _ -> false

samePureAtom :: NeutralExpr -> NeutralExpr -> Boolean
samePureAtom a b
  | samePurePath a b = true
  | otherwise = case peel a, peel b of
      Lit (LitInt x), Lit (LitInt y) -> x == y
      Lit (LitString x), Lit (LitString y) -> x == y
      Lit (LitChar x), Lit (LitChar y) -> x == y
      Lit (LitBoolean x), Lit (LitBoolean y) -> x == y
      Var q1, Var q2 -> q1 == q2
      _, _ -> false

combineTwoOrds :: BackendOperatorOrd -> BackendOperatorOrd -> Maybe BackendOperatorOrd
combineTwoOrds a b = case a, b of
  OpLt, OpEq -> Just OpLte
  OpEq, OpLt -> Just OpLte
  OpGt, OpEq -> Just OpGte
  OpEq, OpGt -> Just OpGte
  OpLt, OpGt -> Just OpNotEq
  OpGt, OpLt -> Just OpNotEq
  _, _ -> Nothing

-- | Fold a 3-arm total-order trichotomy (`<` / `===` / `>` on the same pure
-- | `Int`/`String`/`Char`/`Boolean` operands): merges identical adjacent arms
-- | (`min`/`max` -> 1-arm branch) and drops the redundant 3rd condition & `Fail`.
tryFoldTrichotomyBranch :: Array (Pair NeutralExpr) -> Maybe NeutralExpr
tryFoldTrichotomyBranch = case _ of
  [ Pair c1 e1, Pair c2 e2, Pair c3 e3 ] -> do
    m1 <- matchTotalOrdCond c1
    m2 <- matchTotalOrdCond c2
    m3 <- matchTotalOrdCond c3
    let
      sameKind = m1.kind == m2.kind && m1.kind == m3.kind
      sameOps = samePureAtom m1.left m2.left && samePureAtom m1.left m3.left
        && samePureAtom m1.right m2.right
        && samePureAtom m1.right m3.right
      allThree = m1.ord /= m2.ord && m1.ord /= m3.ord && m2.ord /= m3.ord
    if not (sameKind && sameOps && allThree) then Nothing
    else if samePureAtom e2 e3 then
      Just (NeutralExpr (Branch (NEA.singleton (Pair c1 e1)) e2))
    else case combineTwoOrds m1.ord m2.ord of
      Just mergedOrd | samePureAtom e1 e2 ->
        let
          mergedCond = NeutralExpr (PrimOp (Op2 (totalOrdOp m1.kind mergedOrd) m1.left m1.right))
        in
          Just (NeutralExpr (Branch (NEA.singleton (Pair mergedCond e1)) e3))
      _ ->
        Just (NeutralExpr (Branch (NEA.cons' (Pair c1 e1) [ Pair c2 e2 ]) e3))
  _ -> Nothing
