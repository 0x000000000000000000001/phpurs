-- | Deforestation of primitive `Data.Ord.ord*Impl` comparisons tested solely
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`.
module Phpurs.TastPass.Simplify.OrdDeforest
  ( matchOrdImpl
  , ordTagOf
  , tryDeforestOrdLet
  , tryFoldTrichotomyBranch
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Simplify.Scope
  ( bindsLevel
  , countLevel
  , freeLevels
  , isAtomicSafe
  , mapNonShadowed
  , maxLevel
  )
import Phpurs.TastPass.Simplify.Support (flattenNeutralCall, isCheapPure, peel, samePurePath)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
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

-- | Deforest `let c = ord<T>Impl LT EQ GT a b in ...` when `c` is only inspected
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`, or chained in a 2-level lexicographical
-- | comparison (`let c2 = if isTag EQ c then ord2 a2 b2 else c in ...`).
tryDeforestOrdLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryDeforestOrdLet lvl val body = do
  ord1 <- matchOrdImpl val
  if countLevel lvl body == 0 then Nothing
  else if allUsesAreOrdTag lvl body then
    Just (emitSingleOrdDeforest lvl ord1 body)
  else
    tryDeforestLexOrd lvl ord1 body

emitSingleOrdDeforest
  :: Level
  -> { op :: BackendOperatorOrd -> BackendOperator2
     , left :: NeutralExpr
     , right :: NeutralExpr
     , total :: Boolean
     }
  -> NeutralExpr
  -> NeutralExpr
emitSingleOrdDeforest lvl { op, left, right } body =
  let
    nextLvl = maxLevel body + 1
    leftAtomic = isAtomicSafe left body
    rightAtomic = isAtomicSafe right body
    lLvl = Level nextLvl
    rLvl = Level (nextLvl + 1)
    aExpr = if leftAtomic then left else NeutralExpr (Local Nothing lLvl)
    bExpr = if rightAtomic then right else NeutralExpr (Local Nothing rLvl)
    rewritten = replaceOrdTags lvl op aExpr bExpr body
    withRight =
      if rightAtomic then rewritten else NeutralExpr (Let Nothing rLvl right rewritten)
  in
    if leftAtomic then withRight else NeutralExpr (Let Nothing lLvl left withRight)

tryDeforestLexOrd
  :: Level
  -> { op :: BackendOperatorOrd -> BackendOperator2
     , left :: NeutralExpr
     , right :: NeutralExpr
     , total :: Boolean
     }
  -> NeutralExpr
  -> Maybe NeutralExpr
tryDeforestLexOrd lvl ord1 body = case peel body of
  Let _ lvl2 brExpr inner
    | lvl2 /= lvl
    , countLevel lvl inner == 0
    , countLevel lvl2 inner > 0
    , allUsesAreOrdTag lvl2 inner
    , Branch pairs def <- peel brExpr
    , [ Pair cond rhs2 ] <- NEA.toArray pairs
    , PrimOp (Op1 (OpIsTag eqTag) eqArg) <- peel cond
    , ordTagOf eqTag == Just OpEq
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
        else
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
            rewritten = replaceLexOrdTags lvl2 ord1.op a1 b1 ord2.op ord2.left ord2.right
              (if ord1.total && ord2.total then dropExhaustiveOrdArm lvl2 inner else inner)
            withRight =
              if rightAtomic then rewritten else NeutralExpr (Let Nothing rLvl ord1.right rewritten)
          in
            Just
              (if leftAtomic then withRight else NeutralExpr (Let Nothing lLvl ord1.left withRight))
  _ -> Nothing

dropExhaustiveOrdArm :: Level -> NeutralExpr -> NeutralExpr
dropExhaustiveOrdArm target = go
  where
  tagOfCond c = case peel c of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just o <- ordTagOf tag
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
  -> NeutralExpr
  -> NeutralExpr
  -> (BackendOperatorOrd -> BackendOperator2)
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
replaceLexOrdTags target op1 a1 b1 op2 a2 b2 = go
  where
  cmp1 o = NeutralExpr (PrimOp (Op2 (op1 o) a1 b1))
  cmp2 o = NeutralExpr (PrimOp (Op2 (op2 o) a2 b2))
  bothEq = NeutralExpr (PrimOp (Op2 OpBooleanAnd (cmp1 OpEq) (cmp2 OpEq)))
  lexSide o =
    NeutralExpr
      ( PrimOp
          (Op2 OpBooleanOr (cmp1 o) (NeutralExpr (PrimOp (Op2 OpBooleanAnd (cmp1 OpEq) (cmp2 o)))))
      )
  go (NeutralExpr syntax) = case syntax of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just cmpOp <- ordTagOf tag
      , Local _ l <- peel arg
      , l == target -> case cmpOp of
          OpEq -> bothEq
          OpLt -> lexSide OpLt
          OpGt -> lexSide OpGt
          _ -> NeutralExpr syntax
    other -> mapNonShadowed target go other

matchOrdImpl
  :: NeutralExpr
  -> Maybe
       { op :: BackendOperatorOrd -> BackendOperator2
       , left :: NeutralExpr
       , right :: NeutralExpr
       , total :: Boolean
       }
matchOrdImpl expr =
  let
    Tuple head args = flattenNeutralCall expr
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)), [ lt, eq, gt, left, right ]
        | isOrdering "LT" lt && isOrdering "EQ" eq && isOrdering "GT" gt ->
            map (\{ op, total } -> { op, left, right, total }) (ordImplOpFor name)
      Accessor dict (GetProp "compare"), [ left, right ] ->
        map (\{ op, total } -> { op, left, right, total }) (ordDictOpFor dict)
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "compare")), [ dict, left, right ] ->
        map (\{ op, total } -> { op, left, right, total }) (ordDictOpFor dict)
      _, _ -> Nothing
  where
  ordImplOpFor = case _ of
    "ordIntImpl" -> Just { op: OpIntOrd, total: true }
    "ordNumberImpl" -> Just { op: OpNumberOrd, total: false }
    "ordStringImpl" -> Just { op: OpStringOrd, total: true }
    "ordCharImpl" -> Just { op: OpCharOrd, total: true }
    "ordBooleanImpl" -> Just { op: OpBooleanOrd, total: true }
    _ -> Nothing

  ordDictOpFor d = case peel d of
    Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) -> case name of
      "ordInt" -> Just { op: OpIntOrd, total: true }
      "ordNumber" -> Just { op: OpNumberOrd, total: false }
      "ordString" -> Just { op: OpStringOrd, total: true }
      "ordChar" -> Just { op: OpCharOrd, total: true }
      "ordBoolean" -> Just { op: OpBooleanOrd, total: true }
      _ -> Nothing
    _ -> Nothing

  isOrdering tag e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) _ _ _ [] ->
      name == tag
    Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) ->
      name == tag
    _ -> false

ordTagOf :: Qualified Ident -> Maybe BackendOperatorOrd
ordTagOf = case _ of
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "LT") -> Just OpLt
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "GT") -> Just OpGt
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ") -> Just OpEq
  _ -> Nothing

allUsesAreOrdTag :: Level -> NeutralExpr -> Boolean
allUsesAreOrdTag target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  PrimOp (Op1 (OpIsTag tag) arg)
    | Just _ <- ordTagOf tag
    , Local _ l <- peel arg
    , l == target -> true
  Let _ l val body ->
    allUsesAreOrdTag target val && (l == target || allUsesAreOrdTag target body)
  EffectBind _ l val body ->
    allUsesAreOrdTag target val && (l == target || allUsesAreOrdTag target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreOrdTag target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreOrdTag target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreOrdTag target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreOrdTag target v) (NEA.toArray binds) && allUsesAreOrdTag
          target
          body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreOrdTag target child) true other

replaceOrdTags
  :: Level
  -> (BackendOperatorOrd -> BackendOperator2)
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
replaceOrdTags target op left right = go
  where
  go (NeutralExpr syntax) = case syntax of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just cmpOp <- ordTagOf tag
      , Local _ l <- peel arg
      , l == target ->
          NeutralExpr (PrimOp (Op2 (op cmpOp) left right))
    other -> mapNonShadowed target go other

isPureRepeatable :: NeutralExpr -> Boolean
isPureRepeatable e = case peel e of
  Accessor base (GetProp _) -> isPureRepeatable base
  Accessor base (GetCtorField _ _ _ _ _ _) -> isPureRepeatable base
  _ -> isCheapPure e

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
