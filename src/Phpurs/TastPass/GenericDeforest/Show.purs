-- | Deforest `Data.Show.Generic.genericShow` into direct constructor dispatch
-- | and string formatting without intermediate representation allocations.
module Phpurs.TastPass.GenericDeforest.Show
  ( ShowArgsTree(..)
  , ShowTree(..)
  , deforestShow
  , parseShowTree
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
  , findProp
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
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

data ShowTree
  = ShowSum ShowTree ShowTree
  | ShowCtor String ShowArgsTree
  | ShowNoCtors

data ShowArgsTree
  = ShowArgsProduct ShowArgsTree ShowArgsTree
  | ShowArgsArg NeutralExpr
  | ShowArgsNoArgs

parseShowTree :: Int -> Env -> NeutralExpr -> Maybe ShowTree
parseShowTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowSum")),
          [ l, r ] ->
            ShowSum <$> parseShowTree (fuel - 1) env l <*> parseShowTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowConstructor")),
          [ argsDict, symDict ] -> do
            ctorName <- extractReflectSymbol fuel env symDict
            argsTree <- parseShowArgsTree (fuel - 1) env argsDict
            Just (ShowCtor ctorName argsTree)
          Var
            (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowNoConstructors")),
          [] ->
            Just ShowNoCtors
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseShowTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

parseShowArgsTree :: Int -> Env -> NeutralExpr -> Maybe ShowArgsTree
parseShowArgsTree fuel env e
  | fuel <= 0 = Nothing
  | otherwise =
      let
        Tuple head args = collectFlatApps e
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowArgsProduct")),
          [ l, r ] ->
            ShowArgsProduct <$> parseShowArgsTree (fuel - 1) env l
              <*> parseShowArgsTree (fuel - 1) env r
          Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowArgsArgument")),
          [ dict ] ->
            Just (ShowArgsArg dict)
          Var
            (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShowArgsNoArguments")),
          [] ->
            Just ShowArgsNoArgs
          _, [] -> case resolveAlias fuel env e of
            Just resolved -> parseShowArgsTree (fuel - 1) env resolved
            Nothing -> Nothing
          _, _ -> Nothing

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
      _ -> case resolveAlias fuel env e of
        Just resolved -> extractReflectSymbol (fuel - 1) env resolved
        Nothing -> Nothing

walkShowSum :: Array PathStep -> ShowTree -> Maybe { ctorName :: String, argsTree :: ShowArgsTree }
walkShowSum path tree = case A.uncons path, tree of
  Nothing, ShowCtor ctorName argsTree -> Just { ctorName, argsTree }
  Just { head: GoInl, tail }, ShowSum l _ -> walkShowSum tail l
  Just { head: GoInr, tail }, ShowSum _ r -> walkShowSum tail r
  _, _ -> Nothing

zipShowRep :: RepVal -> ShowArgsTree -> Maybe (Array FieldOp)
zipShowRep rep tree = case rep, tree of
  RepNoArgs, ShowArgsNoArgs -> Just []
  RepField f, ShowArgsArg d -> Just [ { field: f, dict: d } ]
  RepProduct rl rr, ShowArgsProduct tl tr -> (<>) <$> zipShowRep rl tl <*> zipShowRep rr tr
  _, _ -> Nothing

-- | Deforest `genericShow`.
deforestShow :: NeutralExpr -> GenericShape -> ShowTree -> Array NeutralExpr -> Maybe NeutralExpr
deforestShow origExpr shape tree extraArgs = do
  entries <- case shape of
    SingleCtor rep -> case tree of
      ShowCtor ctorName argsTree -> do
        ops <- zipShowRep rep argsTree
        Just [ { ctorQual: Nothing, ctorName, ops } ]
      _ -> Nothing
    MultiCtor ctors ->
      traverse
        ( \c -> do
            { ctorName, argsTree } <- walkShowSum c.sumPath tree
            ops <- zipShowRep c.repVal argsTree
            Just { ctorQual: Just c.ctorQual, ctorName, ops }
        )
        ctors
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
