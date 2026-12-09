-- | Deforestation of primitive `Data.Ord.ord*Impl` comparisons tested solely
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`.
module Phpurs.TastPass.Simplify.OrdDeforest
  ( matchOrdImpl
  , ordTagOf
  , tryDeforestOrdLet
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Simplify.Scope (countLevel, isAtomicSafe, mapNonShadowed, maxLevel)
import Phpurs.TastPass.Simplify.Support (flattenNeutralCall, peel)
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
  )

-- | Deforest `let c = ord<T>Impl LT EQ GT a b in ...` when `c` is only inspected
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`.
tryDeforestOrdLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryDeforestOrdLet lvl val body = do
  { op, left, right } <- matchOrdImpl val
  if countLevel lvl body == 0 || not (allUsesAreOrdTag lvl body) then Nothing
  else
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
      withLeft =
        if leftAtomic then withRight else NeutralExpr (Let Nothing lLvl left withRight)
    in
      Just withLeft

matchOrdImpl
  :: NeutralExpr
  -> Maybe
       { op :: BackendOperatorOrd -> BackendOperator2, left :: NeutralExpr, right :: NeutralExpr }
matchOrdImpl expr =
  let
    Tuple head args = flattenNeutralCall expr
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)), [ lt, eq, gt, left, right ]
        | isOrdering "LT" lt && isOrdering "EQ" eq && isOrdering "GT" gt ->
            map (\op -> { op, left, right }) (ordImplOpFor name)
      Accessor dict (GetProp "compare"), [ left, right ] ->
        map (\op -> { op, left, right }) (ordDictOpFor dict)
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "compare")), [ dict, left, right ] ->
        map (\op -> { op, left, right }) (ordDictOpFor dict)
      _, _ -> Nothing
  where
  ordImplOpFor = case _ of
    "ordIntImpl" -> Just OpIntOrd
    "ordNumberImpl" -> Just OpNumberOrd
    "ordStringImpl" -> Just OpStringOrd
    "ordCharImpl" -> Just OpCharOrd
    "ordBooleanImpl" -> Just OpBooleanOrd
    _ -> Nothing

  ordDictOpFor d = case peel d of
    Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) -> case name of
      "ordInt" -> Just OpIntOrd
      "ordNumber" -> Just OpNumberOrd
      "ordString" -> Just OpStringOrd
      "ordChar" -> Just OpCharOrd
      "ordBoolean" -> Just OpBooleanOrd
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
