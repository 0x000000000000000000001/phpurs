-- | Deforest `Data.Eq.Generic.genericEq` into direct tag and field equality
-- | checks without intermediate representation allocations.
module Phpurs.TastPass.GenericDeforest.Eq (tryDeforestEq) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (peel, rewrapLetFrames)
import Phpurs.TastPass.Common.Scope (maxLevel)
import Phpurs.TastPass.GenericDeforest.Support
  ( DeforestEntry
  , Env
  , FieldOp
  , GenericShape
  , applyArgs
  , collectEntries
  , hoistFieldDicts
  , maxDictLevel
  , parseArgsTree
  , parseSumTree
  , readField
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
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

-- | Parse a `GenericEq` dictionary tree and deforest `genericEq`.
tryDeforestEq
  :: Int
  -> Env
  -> NeutralExpr
  -> GenericShape
  -> NeutralExpr
  -> Array NeutralExpr
  -> Maybe NeutralExpr
tryDeforestEq fuel env origExpr shape dictArg extraArgs = do
  tree <- parseSumTree "Data.Eq.Generic" "genericEqSum" "genericEqConstructor"
    ( \f e -> case _ of
        [ inner ] -> parseArgsTree "Data.Eq.Generic" "genericEq" f e inner
        _ -> Nothing
    )
    fuel
    env
    dictArg
  entries <- collectEntries (\args -> { ctorName: "", args }) shape tree
  let
    base0 = max (maxLevel origExpr) (maxDictLevel (A.concatMap _.ops entries)) + 1
    hoisted = hoistFieldDicts base0 entries
    xLvl = Level hoisted.nextLvl
    yLvl = Level (hoisted.nextLvl + 1)
    xBinder = Tuple (Just (Ident "__gd_x")) xLvl
    yBinder = Tuple (Just (Ident "__gd_y")) yLvl
    xRef = NeutralExpr (Local (Just (Ident "__gd_x")) xLvl)
    yRef = NeutralExpr (Local (Just (Ident "__gd_y")) yLvl)
  body <- buildEqBody xRef yRef hoisted.items
  let
    fnTy = Func [ Any, Any ] Boolean
    fn2 = NeutralExpr (Typed fnTy (NeutralExpr (Abs (NEA.cons' xBinder [ yBinder ]) body)))
    withDicts = rewrapLetFrames hoisted.frames fn2
  Just (applyArgs withDicts extraArgs)

buildEqBody :: NeutralExpr -> NeutralExpr -> Array DeforestEntry -> Maybe NeutralExpr
buildEqBody xRef yRef items = case items of
  [ { ctorQual: Nothing, ops } ] -> Just (buildEqFields xRef yRef ops)
  _ -> do
    pairs <- traverse
      ( \item -> case item.ctorQual of
          Nothing -> Nothing
          Just q ->
            let
              sameTag = NeutralExpr (PrimOp (Op1 (OpIsTag q) yRef))
              rhs =
                if A.null item.ops then sameTag
                else NeutralExpr
                  (PrimOp (Op2 OpBooleanAnd sameTag (buildEqFields xRef yRef item.ops)))
            in
              Just (Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) xRef))) rhs)
      )
      items
    nePairs <- NEA.fromArray pairs
    Just (NeutralExpr (Branch nePairs (NeutralExpr (Fail "Failed pattern match"))))

buildEqFields :: NeutralExpr -> NeutralExpr -> Array FieldOp -> NeutralExpr
buildEqFields xRef yRef ops = case A.uncons ops of
  Nothing -> NeutralExpr (Lit (LitBoolean true))
  Just { head, tail } ->
    foldl
      (\acc op -> NeutralExpr (PrimOp (Op2 OpBooleanAnd acc (emitEqField xRef yRef op))))
      (emitEqField xRef yRef head)
      tail

emitEqField :: NeutralExpr -> NeutralExpr -> FieldOp -> NeutralExpr
emitEqField xRef yRef op =
  let
    a = readField xRef op.field
    b = readField yRef op.field
  in
    case peel op.dict of
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqInt")) ->
        NeutralExpr (PrimOp (Op2 (OpIntOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqString")) ->
        NeutralExpr (PrimOp (Op2 (OpStringOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqBoolean")) ->
        NeutralExpr (PrimOp (Op2 (OpBooleanOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqChar")) ->
        NeutralExpr (PrimOp (Op2 (OpCharOrd OpEq) a b))
      Var (Qualified (Just (ModuleName "Data.Eq")) (Ident "eqNumber")) ->
        NeutralExpr (PrimOp (Op2 (OpNumberOrd OpEq) a b))
      _ ->
        NeutralExpr (App (NeutralExpr (Accessor op.dict (GetProp "eq"))) (NEA.cons' a [ b ]))
