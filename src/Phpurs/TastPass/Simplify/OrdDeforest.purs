-- | Deforestation of primitive `Data.Ord.ord*Impl` comparisons tested solely
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`, including 2-level lexicographical
-- | comparisons. Preserves `Number` non-totality (`NaN` violates trichotomy,
-- | so exhaustive 3-arm collapsing only fires when both comparisons are total).
module Phpurs.TastPass.Simplify.OrdDeforest
  ( tryDeforestOrdLet
  , tryDeforestOrdTag
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (any)
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (peel)
import Phpurs.TastPass.Common.Scope
  ( allNonShadowed
  , bindsLevel
  , freeLevels
  , hasFreeLevel
  , mapNonShadowed
  , maxLevel
  )
import Phpurs.TastPass.Simplify.Scope (isAtomicSafe)
import Phpurs.TastPass.Simplify.Support (flattenNeutralCall, isPureAllocOrAtom)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

type OrdMatch =
  { op :: BackendOperatorOrd -> BackendOperator2
  , left :: NeutralExpr
  , right :: NeutralExpr
  , total :: Boolean
  }

data OrdTag = OrdLT | OrdEQ | OrdGT

derive instance Eq OrdTag

-- | Translate an `Ordering` tag test on a primitive comparison into a boolean
-- | primitive expression. For non-total `Number` comparisons (`ordNumberImpl`),
-- | `GT` is the fallback arm (`!(a < b) && !(a === b)`), which equals `!(a <= b)`
-- | in IEEE-754 and therefore matches `NaN` identically to `ordNumberImpl`.
ordTagExpr
  :: (BackendOperatorOrd -> BackendOperator2)
  -> Boolean
  -> OrdTag
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
ordTagExpr op total tag left right = case tag of
  OrdLT -> NeutralExpr (PrimOp (Op2 (op OpLt) left right))
  OrdEQ -> NeutralExpr (PrimOp (Op2 (op OpEq) left right))
  OrdGT ->
    if total then NeutralExpr (PrimOp (Op2 (op OpGt) left right))
    else NeutralExpr (PrimOp (Op1 OpBooleanNot (NeutralExpr (PrimOp (Op2 (op OpLte) left right)))))

-- | Deforest a standalone `OpIsTag Data.Ordering.{LT,EQ,GT} (ord<T>Impl ...)`
-- | expression, preserving IEEE-754 `NaN` fallback semantics for `Number`.
tryDeforestOrdTag :: Qualified Ident -> NeutralExpr -> Maybe NeutralExpr
tryDeforestOrdTag tag arg = do
  ordTag <- matchOrdTag tag
  ord <- matchOrdImpl arg
  Just (ordTagExpr ord.op ord.total ordTag ord.left ord.right)

-- | Deforest `let c = ord<T>Impl LT EQ GT a b in ...` when `c` is only inspected
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`, or chained in a 2-level lexicographical
-- | comparison (`let c2 = if isTag EQ c then ord2 a2 b2 else c in ...`).
tryDeforestOrdLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryDeforestOrdLet lvl val body = do
  ord1 <- matchOrdImpl val
  if not (hasFreeLevel lvl body) then Nothing
  else if allUsesAreOrdTag lvl body then
    Just (emitSingleOrdDeforest lvl ord1 body)
  else
    tryDeforestLexOrd lvl ord1 body

emitSingleOrdDeforest
  :: Level
  -> OrdMatch
  -> NeutralExpr
  -> NeutralExpr
emitSingleOrdDeforest lvl ord1 body =
  let
    left = ord1.left
    right = ord1.right
    nextLvl = max (maxLevel body) (max (maxLevel left) (maxLevel right)) + 1
    leftAtomic = isAtomicSafe left body
    rightAtomic = isAtomicSafe right body
    lLvl = Level nextLvl
    rLvl = Level (nextLvl + 1)
    aExpr = if leftAtomic then left else NeutralExpr (Local Nothing lLvl)
    bExpr = if rightAtomic then right else NeutralExpr (Local Nothing rLvl)
    rewritten = replaceOrdTags lvl ord1.op ord1.total aExpr bExpr body
    withRight =
      if rightAtomic then rewritten else NeutralExpr (Let Nothing rLvl right rewritten)
  in
    if leftAtomic then withRight else NeutralExpr (Let Nothing lLvl left withRight)

tryDeforestLexOrd :: Level -> OrdMatch -> NeutralExpr -> Maybe NeutralExpr
tryDeforestLexOrd lvl ord1 body = case peel body of
  Let _ lvl2 brExpr inner
    | lvl2 /= lvl
    , not (hasFreeLevel lvl inner)
    , hasFreeLevel lvl2 inner
    , allUsesAreOrdTag lvl2 inner
    , Branch pairs def <- peel brExpr
    , [ Pair cond rhs2 ] <- NEA.toArray pairs
    , PrimOp (Op1 (OpIsTag eqTag) eqArg) <- peel cond
    , matchOrdTag eqTag == Just OrdEQ
    , Local _ lEq <- peel eqArg
    , lEq == lvl
    , Local _ lDef <- peel def
    , lDef == lvl -> do
        ord2 <- matchOrdImpl rhs2
        let
          fvs2 = Set.union (freeLevels ord2.left) (freeLevels ord2.right)
          safe2 = isPureRepeatable ord2.left && isPureRepeatable ord2.right
            && not (Set.member lvl fvs2)
            && not (Set.member lvl2 fvs2)
            && not (any (\l -> bindsLevel l inner) fvs2)
        if not safe2 then Nothing
        else Just (emitLexOrdDeforest lvl2 ord1 ord2 body inner)
  _ -> Nothing

emitLexOrdDeforest :: Level -> OrdMatch -> OrdMatch -> NeutralExpr -> NeutralExpr -> NeutralExpr
emitLexOrdDeforest lvl2 ord1 ord2 body inner =
  let
    nextLvl =
      max (maxLevel body)
        ( max (max (maxLevel ord1.left) (maxLevel ord1.right))
            (max (maxLevel ord2.left) (maxLevel ord2.right))
        ) + 1
    leftAtomic = isAtomicSafe ord1.left inner
    rightAtomic = isAtomicSafe ord1.right inner
    lLvl = Level nextLvl
    rLvl = Level (nextLvl + 1)
    a1 = if leftAtomic then ord1.left else NeutralExpr (Local Nothing lLvl)
    b1 = if rightAtomic then ord1.right else NeutralExpr (Local Nothing rLvl)
    targetInner = if ord1.total && ord2.total then dropExhaustiveOrdArm lvl2 inner else inner
    rewritten = replaceLexOrdTags lvl2 ord1.op ord1.total a1 b1 ord2.op ord2.total ord2.left
      ord2.right
      targetInner
    withRight =
      if rightAtomic then rewritten else NeutralExpr (Let Nothing rLvl ord1.right rewritten)
  in
    if leftAtomic then withRight else NeutralExpr (Let Nothing lLvl ord1.left withRight)

dropExhaustiveOrdArm :: Level -> NeutralExpr -> NeutralExpr
dropExhaustiveOrdArm target = go
  where
  tagOfCond c = case peel c of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just o <- matchOrdTag tag
      , Local _ l <- peel arg
      , l == target -> Just o
    _ -> Nothing
  go (NeutralExpr syntax) = case syntax of
    Branch pairs def
      | [ Pair c1 e1, Pair c2 e2, Pair c3 e3 ] <- NEA.toArray pairs
      , Fail _ <- peel def
      , Just o1 <- tagOfCond c1
      , Just o2 <- tagOfCond c2
      , Just o3 <- tagOfCond c3
      , o1 /= o2 && o1 /= o3 && o2 /= o3 ->
          NeutralExpr (Branch (NEA.cons' (Pair c1 (go e1)) [ Pair c2 (go e2) ]) (go e3))
    other -> mapNonShadowed target go other

replaceLexOrdTags
  :: Level
  -> (BackendOperatorOrd -> BackendOperator2)
  -> Boolean
  -> NeutralExpr
  -> NeutralExpr
  -> (BackendOperatorOrd -> BackendOperator2)
  -> Boolean
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
replaceLexOrdTags target op1 total1 a1 b1 op2 total2 a2 b2 = go
  where
  cmp1 tag = ordTagExpr op1 total1 tag a1 b1
  cmp2 tag = ordTagExpr op2 total2 tag a2 b2
  bothEq = NeutralExpr (PrimOp (Op2 OpBooleanAnd (cmp1 OrdEQ) (cmp2 OrdEQ)))
  lexSide tag =
    NeutralExpr
      ( PrimOp
          ( Op2 OpBooleanOr (cmp1 tag)
              (NeutralExpr (PrimOp (Op2 OpBooleanAnd (cmp1 OrdEQ) (cmp2 tag))))
          )
      )
  go (NeutralExpr syntax) = case syntax of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just ordTag <- matchOrdTag tag
      , Local _ l <- peel arg
      , l == target -> case ordTag of
          OrdEQ -> bothEq
          OrdLT -> lexSide OrdLT
          OrdGT -> lexSide OrdGT
    other -> mapNonShadowed target go other

matchOrdImpl :: NeutralExpr -> Maybe OrdMatch
matchOrdImpl expr =
  let
    Tuple head args = flattenNeutralCall expr
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)), [ lt, eq, gt, left, right ]
        | isOrdering "LT" lt && isOrdering "EQ" eq && isOrdering "GT" gt ->
            map (\{ op, total } -> { op, left, right, total }) (ordOpFor true name)
      Accessor dict (GetProp "compare"), [ left, right ] ->
        map (\{ op, total } -> { op, left, right, total }) (ordDictOpFor dict)
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "compare")), [ dict, left, right ] ->
        map (\{ op, total } -> { op, left, right, total }) (ordDictOpFor dict)
      _, _ -> Nothing
  where
  ordDictOpFor d = case peel d of
    Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) -> ordOpFor false name
    _ -> Nothing

  isOrdering tag e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) _ _ _ [] ->
      name == tag
    Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) ->
      name == tag
    _ -> false

-- | Primitive `Ord` operator table. `Number` has `total: false` because `NaN`
-- | violates trichotomy.
ordOpFor
  :: Boolean -> String -> Maybe { op :: BackendOperatorOrd -> BackendOperator2, total :: Boolean }
ordOpFor isImpl name =
  let
    sfx = if isImpl then "Impl" else ""
  in
    if name == "ordInt" <> sfx then Just { op: OpIntOrd, total: true }
    else if name == "ordNumber" <> sfx then Just { op: OpNumberOrd, total: false }
    else if name == "ordString" <> sfx then Just { op: OpStringOrd, total: true }
    else if name == "ordChar" <> sfx then Just { op: OpCharOrd, total: true }
    else if name == "ordBoolean" <> sfx then Just { op: OpBooleanOrd, total: true }
    else Nothing

matchOrdTag :: Qualified Ident -> Maybe OrdTag
matchOrdTag = case _ of
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "LT") -> Just OrdLT
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "GT") -> Just OrdGT
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ") -> Just OrdEQ
  _ -> Nothing

allUsesAreOrdTag :: Level -> NeutralExpr -> Boolean
allUsesAreOrdTag target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just _ <- matchOrdTag tag
      , Local _ l <- peel arg
      , l == target -> true
    other -> allNonShadowed target go other

replaceOrdTags
  :: Level
  -> (BackendOperatorOrd -> BackendOperator2)
  -> Boolean
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
replaceOrdTags target op total left right = go
  where
  go (NeutralExpr syntax) = case syntax of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just ordTag <- matchOrdTag tag
      , Local _ l <- peel arg
      , l == target ->
          ordTagExpr op total ordTag left right
    other -> mapNonShadowed target go other

isPureRepeatable :: NeutralExpr -> Boolean
isPureRepeatable e = case peel e of
  Accessor base (GetProp _) -> isPureRepeatable base
  Accessor base (GetCtorField _ _ _ _ _ _) -> isPureRepeatable base
  _ -> isPureAllocOrAtom e
