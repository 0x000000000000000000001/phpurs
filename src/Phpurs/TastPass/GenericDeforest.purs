-- | General deforestation of `Data.Generic.Rep` typeclass derivations
-- | (`Data.Eq.Generic.genericEq`, `Data.Ord.Generic.genericCompare`,
-- | `Data.Show.Generic.genericShow`).
-- |
-- | When applied to a statically known `Generic` dictionary `{ to, from }`
-- | (where `from` maps ADT constructors via `OpIsTag` / direct field projections
-- | into `Inl` / `Inr` / `Product` / `NoArguments` trees) and a finite static
-- | `generic{Eq,Ord,Show}{Sum,Constructor,Product,Argument,NoArguments}`
-- | dictionary tree, this pass compiles the operation directly into native
-- | `OpIsTag` branch dispatch and direct field comparisons/formatting with zero
-- | intermediate `Inl`/`Inr`/`Product` heap allocations and zero sum-tree
-- | closure dispatch.
module Phpurs.TastPass.GenericDeforest (optimize) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.GenericDeforest.Eq (deforestEq, parseEqTree)
import Phpurs.TastPass.GenericDeforest.Ord (deforestOrd, parseOrdTree)
import Phpurs.TastPass.GenericDeforest.Parse (parseGenericDict, resolveGeneric)
import Phpurs.TastPass.GenericDeforest.Show (deforestShow, parseShowTree)
import Phpurs.TastPass.GenericDeforest.Support (Env, collectFlatApps, peel)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

optimize :: BackendModule -> BackendModule
optimize mod =
  let
    allBindings = A.concatMap _.bindings mod.bindings
    topBindings = Map.fromFoldable allBindings
    genericMap = Map.fromFoldable
      ( A.mapMaybe
          (\(Tuple ident expr) -> map (\g -> Tuple ident g) (parseGenericDict expr))
          allBindings
      )
  in
    if Map.isEmpty genericMap then mod
    else
      let
        env0 :: Env
        env0 = { modName: mod.name, topBindings, genericMap, locals: Map.empty }
      in
        mod
          { bindings = map
              ( \g -> g
                  { bindings = map
                      (\(Tuple ident expr) -> Tuple ident (rewriteExpr env0 expr))
                      g.bindings
                  }
              )
              mod.bindings
          }

-- | Rewrite all `genericEq` / `genericCompare` / `genericShow` applications in
-- | scope while tracking local `Let` bindings so CSE'd dict trees are resolved.
rewriteExpr :: Env -> NeutralExpr -> NeutralExpr
rewriteExpr env expr@(NeutralExpr syntax) = case syntax of
  Let mbId lvl val body ->
    let
      val' = rewriteExpr env val
      env' = env { locals = Map.insert lvl val' env.locals }
    in
      NeutralExpr (Let mbId lvl val' (rewriteExpr env' body))
  EffectBind mbId lvl val body ->
    let
      val' = rewriteExpr env val
      env' = env { locals = Map.delete lvl env.locals }
    in
      NeutralExpr (EffectBind mbId lvl val' (rewriteExpr env' body))
  Abs params body ->
    let
      env' = env
        { locals = foldl (\m (Tuple _ l) -> Map.delete l m) env.locals (NEA.toArray params) }
    in
      NeutralExpr (Abs params (rewriteExpr env' body))
  UncurriedAbs params body ->
    let
      env' = env { locals = foldl (\m (Tuple _ l) -> Map.delete l m) env.locals params }
    in
      NeutralExpr (UncurriedAbs params (rewriteExpr env' body))
  UncurriedEffectAbs params body ->
    let
      env' = env { locals = foldl (\m (Tuple _ l) -> Map.delete l m) env.locals params }
    in
      NeutralExpr (UncurriedEffectAbs params (rewriteExpr env' body))
  LetRec lvl binds body ->
    let
      env' = env { locals = Map.delete lvl env.locals }
    in
      NeutralExpr
        ( LetRec lvl
            (map (\(Tuple id v) -> Tuple id (rewriteExpr env' v)) binds)
            (rewriteExpr env' body)
        )
  App _ _ ->
    case tryDeforestGeneric env expr of
      Just deforested -> rewriteExpr env deforested
      Nothing -> NeutralExpr (map (rewriteExpr env) syntax)
  _ -> NeutralExpr (map (rewriteExpr env) syntax)

tryDeforestGeneric :: Env -> NeutralExpr -> Maybe NeutralExpr
tryDeforestGeneric env expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Var (Qualified (Just (ModuleName "Data.Eq.Generic")) (Ident "genericEq"))
        | A.length allArgs >= 2
        , [ genArg, dictArg ] <- A.take 2 allArgs -> do
            shape <- resolveGeneric env genArg
            tree <- parseEqTree 32 env dictArg
            deforestEq expr shape tree (A.drop 2 allArgs)
      Var (Qualified (Just (ModuleName "Data.Ord.Generic")) (Ident "genericCompare"))
        | A.length allArgs >= 2
        , [ genArg, dictArg ] <- A.take 2 allArgs -> do
            shape <- resolveGeneric env genArg
            tree <- parseOrdTree 32 env dictArg
            deforestOrd expr shape tree (A.drop 2 allArgs)
      Var (Qualified (Just (ModuleName "Data.Show.Generic")) (Ident "genericShow"))
        | A.length allArgs >= 2
        , [ genArg, dictArg ] <- A.take 2 allArgs -> do
            shape <- resolveGeneric env genArg
            tree <- parseShowTree 32 env dictArg
            deforestShow expr shape tree (A.drop 2 allArgs)
      _ -> Nothing
