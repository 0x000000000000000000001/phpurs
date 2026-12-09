-- | Deforest `Data.Eq.Generic.genericEq` into direct tag and field equality
-- | checks without intermediate representation allocations.
module Phpurs.TastPass.GenericDeforest.Eq
  ( EqTree(..)
  , deforestEq
  , parseEqTree
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.GenericDeforest.Support
  ( DeforestEntry
  , Env
  , FieldOp
  , GenericShape(..)
  , PathStep(..)
  , RepVal(..)
  , applyArgs
  , collectFlatApps
  , hoistFieldDicts
  , maxDictLevel
  , maxLevel
  , peel
  , readField
  , resolveAlias
  , rewrapLetFrames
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

data EqTree
  = EqSum EqTree EqTree
  | EqCtor EqTree
  | EqProduct EqTree EqTree
  | EqArg NeutralExpr
  | EqNoArgs
  | EqNoCtors

parseEqTree :: Int -> Env -> NeutralExpr -> Maybe EqTree
parseEqTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqSum")), [ l, r ] ->
            EqSum <$> parseEqTree (fuel - 1) env l <*> parseEqTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqConstructor")),
          [ inner ] ->
            EqCtor <$> parseEqTree (fuel - 1) env inner
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqProduct")),
          [ l, r ] ->
            EqProduct <$> parseEqTree (fuel - 1) env l <*> parseEqTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqArgument")),
          [ dict ] ->
            Just (EqArg dict)
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqNoArguments")), [] ->
            Just EqNoArgs
          Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEqNoConstructors")),
          [] ->
            Just EqNoCtors
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseEqTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

walkEqSum :: Array PathStep -> EqTree -> Maybe EqTree
walkEqSum path tree = case A.uncons path, tree of
  Nothing, EqCtor inner -> Just inner
  Just { head: GoInl, tail }, EqSum l _ -> walkEqSum tail l
  Just { head: GoInr, tail }, EqSum _ r -> walkEqSum tail r
  _, _ -> Nothing

zipEqRep :: RepVal -> EqTree -> Maybe (Array FieldOp)
zipEqRep rep tree = case rep, tree of
  RepNoArgs, EqNoArgs -> Just []
  RepField f, EqArg d -> Just [ { field: f, dict: d } ]
  RepProduct rl rr, EqProduct tl tr -> (<>) <$> zipEqRep rl tl <*> zipEqRep rr tr
  _, _ -> Nothing

-- | Deforest `genericEq`.
deforestEq :: NeutralExpr -> GenericShape -> EqTree -> Array NeutralExpr -> Maybe NeutralExpr
deforestEq origExpr shape tree extraArgs = do
  entries <- case shape of
    SingleCtor rep -> case tree of
      EqCtor inner -> do
        ops <- zipEqRep rep inner
        Just [ { ctorQual: Nothing, ctorName: "", ops } ]
      _ -> Nothing
    MultiCtor ctors ->
      traverse
        ( \c -> do
            inner <- walkEqSum c.sumPath tree
            ops <- zipEqRep c.repVal inner
            Just { ctorQual: Just c.ctorQual, ctorName: "", ops }
        )
        ctors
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
