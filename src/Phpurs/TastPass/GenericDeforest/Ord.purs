-- | Deforest `Data.Ord.Generic.genericCompare` into direct constructor tag and
-- | field comparisons without intermediate representation allocations.
module Phpurs.TastPass.GenericDeforest.Ord
  ( OrdTree(..)
  , deforestOrd
  , parseOrdTree
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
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
  ( ConstructorType(..)
  , ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName(..)
  , ProperName(..)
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

data OrdTree
  = OrdSum OrdTree OrdTree
  | OrdCtor OrdTree
  | OrdProduct OrdTree OrdTree
  | OrdArg NeutralExpr
  | OrdNoArgs
  | OrdNoCtors

parseOrdTree :: Int -> Env -> NeutralExpr -> Maybe OrdTree
parseOrdTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdSum")), [ l, r ] ->
            OrdSum <$> parseOrdTree (fuel - 1) env l <*> parseOrdTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdConstructor")),
          [ inner ] ->
            OrdCtor <$> parseOrdTree (fuel - 1) env inner
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdProduct")),
          [ l, r ] ->
            OrdProduct <$> parseOrdTree (fuel - 1) env l <*> parseOrdTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdArgument")),
          [ dict ] ->
            Just (OrdArg dict)
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdNoArguments")),
          [] ->
            Just OrdNoArgs
          Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericOrdNoConstructors")),
          [] ->
            Just OrdNoCtors
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseOrdTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

walkOrdSum :: Array PathStep -> OrdTree -> Maybe OrdTree
walkOrdSum path tree = case A.uncons path, tree of
  Nothing, OrdCtor inner -> Just inner
  Just { head: GoInl, tail }, OrdSum l _ -> walkOrdSum tail l
  Just { head: GoInr, tail }, OrdSum _ r -> walkOrdSum tail r
  _, _ -> Nothing

zipOrdRep :: RepVal -> OrdTree -> Maybe (Array FieldOp)
zipOrdRep rep tree = case rep, tree of
  RepNoArgs, OrdNoArgs -> Just []
  RepField f, OrdArg d -> Just [ { field: f, dict: d } ]
  RepProduct rl rr, OrdProduct tl tr -> (<>) <$> zipOrdRep rl tl <*> zipOrdRep rr tr
  _, _ -> Nothing

-- | Deforest `genericCompare`.
deforestOrd :: NeutralExpr -> GenericShape -> OrdTree -> Array NeutralExpr -> Maybe NeutralExpr
deforestOrd origExpr shape tree extraArgs = do
  entries <- case shape of
    SingleCtor rep -> case tree of
      OrdCtor inner -> do
        ops <- zipOrdRep rep inner
        Just [ { ctorQual: Nothing, ctorName: "", ops } ]
      _ -> Nothing
    MultiCtor ctors ->
      traverse
        ( \c -> do
            inner <- walkOrdSum c.sumPath tree
            ops <- zipOrdRep c.repVal inner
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
    nextLvl = hoisted.nextLvl + 2
  body <- buildOrdBody nextLvl xRef yRef hoisted.items
  let
    orderingTy = ADT "Data.Ordering.Ordering" [ "Data", "Ordering", "Ordering" ] []
    fnTy = Func [ Any, Any ] orderingTy
    fn2 = NeutralExpr (Typed fnTy (NeutralExpr (Abs (NEA.cons' xBinder [ yBinder ]) body)))
    withDicts = rewrapLetFrames hoisted.frames fn2
  Just (applyArgs withDicts extraArgs)

buildOrdBody :: Int -> NeutralExpr -> NeutralExpr -> Array DeforestEntry -> Maybe NeutralExpr
buildOrdBody startLvl xRef yRef items = case items of
  [ { ctorQual: Nothing, ops } ] -> Just (buildOrdFields startLvl xRef yRef ops)
  _ -> do
    let tagYLvl = Level startLvl
    let tagYRef = NeutralExpr (Local (Just (Ident "__gd_tag_y")) tagYLvl)
    tagYExpr <- buildOrdTagY yRef items
    xPairs <- traverse (buildOrdXPair (A.length items) startLvl xRef yRef tagYRef)
      (A.mapWithIndex Tuple items)
    neXPairs <- NEA.fromArray xPairs
    Just
      ( NeutralExpr
          ( Let (Just (Ident "__gd_tag_y")) tagYLvl tagYExpr
              (NeutralExpr (Branch neXPairs (NeutralExpr (Fail "Failed pattern match"))))
          )
      )

buildOrdTagY :: NeutralExpr -> Array DeforestEntry -> Maybe NeutralExpr
buildOrdTagY yRef items = do
  tagYPairs <- traverse
    ( \(Tuple idx item) -> case item.ctorQual of
        Nothing -> Nothing
        Just q -> Just
          (Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) yRef))) (NeutralExpr (Lit (LitInt idx))))
    )
    (A.mapWithIndex Tuple items)
  neTagYPairs <- NEA.fromArray tagYPairs
  Just (NeutralExpr (Branch neTagYPairs (NeutralExpr (Fail "Failed pattern match"))))

buildOrdXPair
  :: Int
  -> Int
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> Tuple Int DeforestEntry
  -> Maybe (Pair NeutralExpr)
buildOrdXPair m startLvl xRef yRef tagYRef (Tuple idx item) = case item.ctorQual of
  Nothing -> Nothing
  Just q ->
    let
      sameBranch = buildOrdFields (startLvl + 1) xRef yRef item.ops
      eqCond = NeutralExpr
        (PrimOp (Op2 (OpIntOrd OpEq) tagYRef (NeutralExpr (Lit (LitInt idx)))))
      rhs =
        if m <= 1 then sameBranch
        else if idx == 0 then
          NeutralExpr (Branch (NEA.singleton (Pair eqCond sameBranch)) orderingCtorLT)
        else if idx == m - 1 then
          NeutralExpr (Branch (NEA.singleton (Pair eqCond sameBranch)) orderingCtorGT)
        else
          let
            ltCond = NeutralExpr
              (PrimOp (Op2 (OpIntOrd OpLt) (NeutralExpr (Lit (LitInt idx))) tagYRef))
          in
            NeutralExpr
              ( Branch (NEA.cons' (Pair eqCond sameBranch) [ Pair ltCond orderingCtorLT ])
                  orderingCtorGT
              )
    in
      Just (Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) xRef))) rhs)

buildOrdFields :: Int -> NeutralExpr -> NeutralExpr -> Array FieldOp -> NeutralExpr
buildOrdFields startLvl xRef yRef ops = go startLvl ops
  where
  go lvl xs = case A.uncons xs of
    Nothing -> orderingCtorEQ
    Just { head, tail }
      | A.null tail -> emitOrdField xRef yRef head
      | otherwise ->
          let
            rLvl = Level lvl
            rRef = NeutralExpr (Local (Just (Ident "__gd_ord")) rLvl)
            isEq = NeutralExpr
              ( PrimOp
                  ( Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ"))) rRef
                  )
              )
          in
            NeutralExpr
              ( Let (Just (Ident "__gd_ord")) rLvl (emitOrdField xRef yRef head)
                  (NeutralExpr (Branch (NEA.singleton (Pair isEq (go (lvl + 1) tail))) rRef))
              )

emitOrdField :: NeutralExpr -> NeutralExpr -> FieldOp -> NeutralExpr
emitOrdField xRef yRef op =
  let
    a = readField xRef op.field
    b = readField yRef op.field
    primImpl name = NeutralExpr
      ( App (NeutralExpr (Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name))))
          (NEA.cons' orderingCtorLT [ orderingCtorEQ, orderingCtorGT, a, b ])
      )
  in
    case peel op.dict of
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordInt")) -> primImpl "ordIntImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordString")) -> primImpl "ordStringImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordChar")) -> primImpl "ordCharImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordBoolean")) -> primImpl
        "ordBooleanImpl"
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "ordNumber")) -> primImpl "ordNumberImpl"
      _ ->
        NeutralExpr (App (NeutralExpr (Accessor op.dict (GetProp "compare"))) (NEA.cons' a [ b ]))

orderingCtorLT :: NeutralExpr
orderingCtorLT = NeutralExpr
  ( CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident "LT")) SumType
      (ProperName "Ordering")
      (Ident "LT")
      []
  )

orderingCtorEQ :: NeutralExpr
orderingCtorEQ = NeutralExpr
  ( CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ")) SumType
      (ProperName "Ordering")
      (Ident "EQ")
      []
  )

orderingCtorGT :: NeutralExpr
orderingCtorGT = NeutralExpr
  ( CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident "GT")) SumType
      (ProperName "Ordering")
      (Ident "GT")
      []
  )
