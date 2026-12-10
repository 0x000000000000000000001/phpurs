-- | Top-level partial and higher-order function specialization on `NeutralExpr`.
-- |
-- | When a top-level binding applies a small, pure, non-recursive local HOF to
-- | concrete pure callbacks/functions/constructors (e.g.
-- | `stepAsc = stepWith iterMapL IterNext (\_ -> IterDone)`), specializes the
-- | HOF body at the binding site so subsequent beta-reduction and `LetRecLift`
-- | emit a direct, zero-closure native function with known static arity.
module Phpurs.TastPass.Simplify.PartialHof
  ( HofDef
  , HofMap
  , collectLocalHofs
  , trySpecializeTopApp
  ) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , collectFlatApps
  , peel
  , peelOuterTyped
  , rewrapOuterTyped
  )
import Phpurs.TastPass.Common.Scope (countLevel, maxLevel, traverseNonShadowed)
import Phpurs.TastPass.Simplify.Scope (freshenAbsM, freshenBindersM)
import Phpurs.TastPass.Simplify.Support (exprSize, isPureAllocOrAtom, wrapLets)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ExprType, Ident, ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

type HofDef =
  { params :: Array Binder
  , body :: NeutralExpr
  , calledIndices :: Set Int
  }

type HofMap = Map Ident HofDef

collectLocalHofs :: BackendModule -> HofMap
collectLocalHofs mod = foldl addGroup Map.empty mod.bindings
  where
  addGroup acc g
    | g.recursive = acc
    | otherwise = foldl (addBinding mod.name) acc g.bindings

addBinding :: ModuleName -> HofMap -> Tuple Ident NeutralExpr -> HofMap
addBinding modName acc (Tuple ident expr) =
  let
    Tuple params body = collectOuterAbs expr
    nParams = A.length params
  in
    if nParams < 1 || nParams > Budget.partialHofMaxParams then acc
    else if exprSize body > Budget.partialHofMaxNodes then acc
    else if hasEffectOrSelfRef modName ident body then acc
    else
      let
        calledLvls = collectCalledLevels body
        calledIndices = Set.fromFoldable $ A.mapMaybe identity $
          A.mapWithIndex
            (\i (Tuple _ lvl) -> if Set.member lvl calledLvls then Just i else Nothing)
            params
      in
        if Set.isEmpty calledIndices then acc
        else Map.insert ident { params, body, calledIndices } acc

collectOuterAbs :: NeutralExpr -> Tuple (Array Binder) NeutralExpr
collectOuterAbs e = case peel e of
  Abs ps body ->
    let
      Tuple more inner = collectOuterAbs body
    in
      Tuple (NEA.toArray ps <> more) inner
  _ -> Tuple [] e

hasEffectOrSelfRef :: ModuleName -> Ident -> NeutralExpr -> Boolean
hasEffectOrSelfRef modName selfIdent = go
  where
  go (NeutralExpr syntax) = case syntax of
    EffectBind _ _ _ _ -> true
    EffectPure _ -> true
    EffectDefer _ -> true
    PrimEffect _ -> true
    UncurriedEffectAbs _ _ -> true
    UncurriedEffectApp _ _ -> true
    Var (Qualified (Just m) i) | m == modName && i == selfIdent -> true
    other -> any go other

-- | Collect levels appearing in `App`/`UncurriedApp` head position. Benign
-- | over-approximation if an inner binder reuses a parameter level.
collectCalledLevels :: NeutralExpr -> Set Level
collectCalledLevels = go
  where
  go (NeutralExpr syntax) = case syntax of
    App fn args ->
      let
        headSet = case peel fn of
          Local _ l -> Set.singleton l
          _ -> Set.empty
      in
        Set.unions ([ headSet, go fn ] <> map go (NEA.toArray args))
    UncurriedApp fn args ->
      let
        headSet = case peel fn of
          Local _ l -> Set.singleton l
          _ -> Set.empty
      in
        Set.unions ([ headSet, go fn ] <> map go args)
    other -> foldl (\acc child -> Set.union acc (go child)) Set.empty other

trySpecializeTopApp
  :: ModuleName -> Map Ident Int -> HofMap -> Ident -> NeutralExpr -> Maybe NeutralExpr
trySpecializeTopApp modName localArities hofs selfIdent expr =
  let
    Tuple outerTys core = peelOuterTyped expr
    Tuple head args = collectFlatApps core
    nArgs = A.length args
  in
    case peel head of
      Var (Qualified (Just m) hofIdent)
        | m == modName
        , hofIdent /= selfIdent
        , nArgs >= 1
        , Just hof <- Map.lookup hofIdent hofs
        , nArgs <= A.length hof.params
        , all (isSafeHofArg modName localArities) args
        , hasSpecializableCallback modName localArities hof.calledIndices args ->
            specializeHof outerTys (maxLevel expr + 1) hof args
      _ -> Nothing

isSafeHofArg :: ModuleName -> Map Ident Int -> NeutralExpr -> Boolean
isSafeHofArg modName localArities arg = case peel arg of
  Var (Qualified (Just m) i) | m == modName && Map.member i localArities -> true
  CtorSaturated _ _ _ _ fs -> all (\(Tuple _ v) -> isSafeHofArg modName localArities v) fs
  _ -> isPureAllocOrAtom arg

isConcreteCallable :: ModuleName -> Map Ident Int -> NeutralExpr -> Boolean
isConcreteCallable modName localArities arg = case peel arg of
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  CtorDef _ _ _ _ -> true
  Var (Qualified (Just m) i) | m == modName && Map.member i localArities -> true
  _ -> false

hasSpecializableCallback :: ModuleName -> Map Ident Int -> Set Int -> Array NeutralExpr -> Boolean
hasSpecializableCallback modName localArities calledIndices args =
  any identity $ A.mapWithIndex
    (\i a -> Set.member i calledIndices && isConcreteCallable modName localArities a)
    args

specializeHof :: Array ExprType -> Int -> HofDef -> Array NeutralExpr -> Maybe NeutralExpr
specializeHof outerTys startLvl hof args = do
  neParams <- NEA.fromArray hof.params
  let
    Tuple (Tuple neFresh freshBody) nextLvl = runState (freshenAbsM neParams hof.body) startLvl
    freshParams = NEA.toArray neFresh
    nArgs = A.length args
    applied = A.zip (A.take nArgs freshParams) args
    remaining = A.drop nArgs freshParams
    Tuple subbed _ = runState (applySubsts applied freshBody) nextLvl
    wrapped = case NEA.fromArray remaining of
      Just neRem -> NeutralExpr (Abs neRem subbed)
      Nothing -> subbed
  Just (rewrapOuterTyped outerTys wrapped)

applySubsts :: Array (Tuple Binder NeutralExpr) -> NeutralExpr -> State Int NeutralExpr
applySubsts pairs body0 = foldl step (pure body0) pairs
  where
  step accM (Tuple binder@(Tuple _ pLvl) arg) = do
    cur <- accM
    let uses = countLevel pLvl cur
    if uses == 0 then pure cur
    else if uses == 1 || isTinyZeroBloat arg || exprSize arg <= Budget.partialHofMaxSpecializations then
      substLevelM pLvl arg cur
    else
      pure (wrapLets [ Tuple binder arg ] cur)

isTinyZeroBloat :: NeutralExpr -> Boolean
isTinyZeroBloat e = case peel e of
  Var _ -> true
  CtorDef _ _ _ _ -> true
  Lit _ -> true
  _ -> false

-- | Freshens `rep` at every substituted occurrence to prevent binder collisions.
substLevelM :: Level -> NeutralExpr -> NeutralExpr -> State Int NeutralExpr
substLevelM target rep = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == target -> freshenBindersM rep
    other -> traverseNonShadowed target go other
