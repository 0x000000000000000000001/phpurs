-- | Parse `Data.Generic.Rep.Generic` dictionaries into constructor-to-rep
-- | shapes for deforestation.
module Phpurs.TastPass.GenericDeforest.Parse
  ( parseGenericDict
  , resolveGeneric
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.GenericDeforest.Support
  ( CtorRep
  , Env
  , GenericShape(..)
  , PathStep(..)
  , RepVal(..)
  , findProp
  , peel
  )
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

-- | Parse a `Generic` dictionary `{ to: ..., from: \x -> ... }` into its
-- | constructor-to-representation mapping.
parseGenericDict :: NeutralExpr -> Maybe GenericShape
parseGenericDict expr = case peel expr of
  Lit (LitRecord props) -> do
    fromExpr <- findProp "from" props
    parseFromLambda fromExpr
  _ -> Nothing

resolveGeneric :: Env -> NeutralExpr -> Maybe GenericShape
resolveGeneric env e = case peel e of
  Var (Qualified (Just m) ident) | m == env.modName ->
    Map.lookup ident env.genericMap
  Local _ lvl ->
    Map.lookup lvl env.locals >>= parseGenericDict
  _ -> parseGenericDict e

parseFromLambda :: NeutralExpr -> Maybe GenericShape
parseFromLambda expr = case peel expr of
  Abs params body
    | [ Tuple _ xLvl ] <- NEA.toArray params ->
        case peel body of
          Branch pairs def
            | Fail _ <- peel def -> do
                ctors <- traverse (parseCtorBranch xLvl) (NEA.toArray pairs)
                let quals = map _.ctorQual ctors
                let paths = map _.sumPath ctors
                if
                  A.null ctors
                    || A.length (A.nub quals) /= A.length quals
                    || A.length (A.nub paths) /= A.length paths then Nothing
                else Just (MultiCtor (A.sortWith _.sumPath ctors))
          _ -> do
            Tuple sumPath repVal <- parseSumAndRep xLvl body
            if A.null sumPath then Just (SingleCtor repVal)
            else Nothing
  _ -> Nothing

parseCtorBranch :: Level -> Pair NeutralExpr -> Maybe CtorRep
parseCtorBranch xLvl (Pair cond rhs) = case peel cond of
  PrimOp (Op1 (OpIsTag ctorQual) subj)
    | Local _ l <- peel subj
    , l == xLvl -> do
        Tuple sumPath repVal <- parseSumAndRep xLvl rhs
        Just { ctorQual, sumPath, repVal }
  _ -> Nothing

parseSumAndRep :: Level -> NeutralExpr -> Maybe (Tuple (Array PathStep) RepVal)
parseSumAndRep xLvl = go []
  where
  go path e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "Inl")) _ _ _
      [ Tuple _ inner ] -> go (A.snoc path GoInl) inner
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "Inr")) _ _ _
      [ Tuple _ inner ] -> go (A.snoc path GoInr) inner
    _ -> do
      repVal <- parseRepVal xLvl e
      Just (Tuple path repVal)

parseRepVal :: Level -> NeutralExpr -> Maybe RepVal
parseRepVal xLvl = go
  where
  go e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "NoArguments")) _ _ _ [] ->
      Just RepNoArgs
    Var (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "NoArguments")) ->
      Just RepNoArgs
    CtorSaturated (Qualified (Just (ModuleName "Data.Generic.Rep")) (Ident "Product")) _ _ _
      [ Tuple _ l, Tuple _ r ] ->
      RepProduct <$> go l <*> go r
    Accessor subj (GetCtorField ctorQual _ tyName ctorIdent prop idx)
      | Local _ l <- peel subj
      , l == xLvl ->
          Just (RepField { ctorQual, tyName, ctorIdent, prop, idx })
    _ -> Nothing
