-- | Deforest `Data.Show.Generic.genericShow` into direct constructor dispatch
-- | and string formatting without intermediate representation allocations.
module Phpurs.TastPass.GenericDeforest.Show (tryDeforestShow) where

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
  , findProp
  , hoistFieldDicts
  , maxDictLevel
  , parseArgsTree
  , parseSumTree
  , readField
  , resolveAlias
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
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

extractReflectSymbol :: Int -> Env -> NeutralExpr -> Maybe String
extractReflectSymbol fuel env e
  | fuel <= 0 = Nothing
  | otherwise = case peel e of
      Lit (LitRecord props) -> do
        fn <- findProp "reflectSymbol" props
        case peel fn of
          Abs _ body -> case peel body of
            Lit (LitString s) -> Just s
            _ -> Nothing
          _ -> Nothing
      _ -> resolveAlias env e >>= extractReflectSymbol (fuel - 1) env

-- | Parse a `GenericShow` dictionary tree and deforest `genericShow`.
tryDeforestShow
  :: Int
  -> Env
  -> NeutralExpr
  -> GenericShape
  -> NeutralExpr
  -> Array NeutralExpr
  -> Maybe NeutralExpr
tryDeforestShow fuel env origExpr shape dictArg extraArgs = do
  tree <- parseSumTree "Data.Show.Generic" "genericShowSum" "genericShowConstructor"
    ( \f e -> case _ of
        [ argsDict, symDict ] -> do
          ctorName <- extractReflectSymbol (f + 1) e symDict
          args <- parseArgsTree "Data.Show.Generic" "genericShowArgs" f e argsDict
          Just { ctorName, args }
        _ -> Nothing
    )
    fuel
    env
    dictArg
  entries <- collectEntries identity shape tree
  let
    base0 = max (maxLevel origExpr) (maxDictLevel (A.concatMap _.ops entries)) + 1
    hoisted = hoistFieldDicts base0 entries
    xLvl = Level hoisted.nextLvl
    xBinder = Tuple (Just (Ident "__gd_x")) xLvl
    xRef = NeutralExpr (Local (Just (Ident "__gd_x")) xLvl)
  body <- buildShowBody xRef hoisted.items
  let
    fnTy = Func [ Any ] String
    fn1 = NeutralExpr (Typed fnTy (NeutralExpr (Abs (NEA.singleton xBinder) body)))
    withDicts = rewrapLetFrames hoisted.frames fn1
  Just (applyArgs withDicts extraArgs)

buildShowBody :: NeutralExpr -> Array DeforestEntry -> Maybe NeutralExpr
buildShowBody xRef items = case items of
  [ { ctorQual: Nothing, ctorName, ops } ] -> Just (buildShowCtor xRef ctorName ops)
  _ -> do
    pairs <- traverse
      ( \item -> case item.ctorQual of
          Nothing -> Nothing
          Just q ->
            Just
              ( Pair (NeutralExpr (PrimOp (Op1 (OpIsTag q) xRef)))
                  (buildShowCtor xRef item.ctorName item.ops)
              )
      )
      items
    nePairs <- NEA.fromArray pairs
    Just (NeutralExpr (Branch nePairs (NeutralExpr (Fail "Failed pattern match"))))

-- | Matches `Data.Show.Generic.genericShowConstructor` verbatim:
-- |   - 0 args: `"CtorName"`
-- |   - N args: `"(CtorName " <> show a0 <> " " <> show a1 <> ... <> ")"`
buildShowCtor :: NeutralExpr -> String -> Array FieldOp -> NeutralExpr
buildShowCtor xRef ctorName ops = case A.uncons ops of
  Nothing -> NeutralExpr (Lit (LitString ctorName))
  Just { head, tail } ->
    let
      prefix = NeutralExpr (Lit (LitString ("(" <> ctorName <> " ")))
      first = strAppend prefix (emitShowField xRef head)
      withRest = foldl
        ( \acc op -> strAppend (strAppend acc (NeutralExpr (Lit (LitString " "))))
            (emitShowField xRef op)
        )
        first
        tail
    in
      strAppend withRest (NeutralExpr (Lit (LitString ")")))

strAppend :: NeutralExpr -> NeutralExpr -> NeutralExpr
strAppend a b = NeutralExpr (PrimOp (Op2 OpStringAppend a b))

emitShowField :: NeutralExpr -> FieldOp -> NeutralExpr
emitShowField xRef op =
  let
    a = readField xRef op.field
    primShow name = NeutralExpr
      ( App (NeutralExpr (Var (Qualified (Just (ModuleName "Data.Show")) (Ident name))))
          (NEA.singleton a)
      )
  in
    case peel op.dict of
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showInt")) -> primShow "showIntImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showString")) -> primShow
        "showStringImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showChar")) -> primShow "showCharImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showNumber")) -> primShow
        "showNumberImpl"
      Var (Qualified (Just (ModuleName "Data.Show")) (Ident "showBoolean")) ->
        NeutralExpr
          ( Branch (NEA.singleton (Pair a (NeutralExpr (Lit (LitString "true")))))
              (NeutralExpr (Lit (LitString "false")))
          )
      _ ->
        NeutralExpr (App (NeutralExpr (Accessor op.dict (GetProp "show"))) (NEA.singleton a))
