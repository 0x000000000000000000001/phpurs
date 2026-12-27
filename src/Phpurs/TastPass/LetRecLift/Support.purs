-- | Shared state, binder utilities, substitution, and saturation helpers for
-- | `LetRec` lifting and eta-expansion.
module Phpurs.TastPass.LetRecLift.Support
  ( FvMapping
  , LiftState
  , PureFrame(..)
  , allCallsSaturated
  , allUncurriedCallsSaturated
  , anyCallShadows
  , buildFvMapping
  , collectFreeLocals
  , dedupBinders
  , descendLetRec
  , extractCheapLetFrames
  , flattenAbs
  , flattenWorker
  , isCheapAtomicVal
  , rewriteWorkerCalls
  , sanitizeIdent
  ) where

import Prelude

import Control.Monad.State (State)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.List (List(..))
import Data.List as List
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder, LetFrame, collectFlatApps, peel)
import Phpurs.TastPass.Common.Scope (allNonShadowed, anyNonShadowedTracking, mapNonShadowed)
import PureScript.Backend.Optimizer.Convert (BackendBindingGroup)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level(..))

data PureFrame
  = PureLet LetFrame
  | PureLetRec Level (NEA.NonEmptyArray (Tuple Ident NeutralExpr))

type LiftState =
  { modName :: ModuleName
  , prefix :: String
  , nextWorker :: Int
  , liftedGroups :: Array (BackendBindingGroup Ident NeutralExpr)
  , privateNames :: Set Ident
  }

type FvMapping =
  { oldMb :: Maybe Ident
  , oldLvl :: Level
  , newId :: Maybe Ident
  , newLvl :: Level
  }

flattenAbs :: NeutralExpr -> Maybe { params :: Array Binder, body :: NeutralExpr }
flattenAbs expr = case peel expr of
  Abs ps body ->
    let
      headPs = NEA.toArray ps
    in
      case flattenAbs body of
        Just rest -> Just { params: headPs <> rest.params, body: rest.body }
        Nothing -> Just { params: headPs, body }
  _ -> Nothing

flattenWorker
  :: NeutralExpr -> Maybe { isUncurried :: Boolean, params :: Array Binder, body :: NeutralExpr }
flattenWorker expr = case peel expr of
  UncurriedAbs ps body | not (A.null ps) ->
    Just { isUncurried: true, params: ps, body }
  _ ->
    map (\f -> { isUncurried: false, params: f.params, body: f.body }) (flattenAbs expr)

extractCheapLetFrames :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractCheapLetFrames expr = case peel expr of
  Let ident lvl val body | isCheapAtomicVal val ->
    let
      Tuple rest inner = extractCheapLetFrames body
    in
      Tuple (A.cons { ident, level: lvl, value: val } rest) inner
  _ -> Tuple [] expr

-- | Zero-allocation atomic values and direct property reads on locals/globals
-- | that may safely float across `LetRec` boundaries. Deliberately excludes
-- | allocating literals (`LitArray`, `LitRecord`) and closures (`Abs`).
isCheapAtomicVal :: NeutralExpr -> Boolean
isCheapAtomicVal expr = case peel expr of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Local _ _ -> true
  Var _ -> true
  CtorSaturated _ _ _ _ [] -> true
  Accessor target (GetProp _) -> case peel target of
    Local _ _ -> true
    Var _ -> true
    _ -> false
  _ -> false

descendLetRec
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Level
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> State LiftState NeutralExpr
descendLetRec liftExpr goLvl binds recBody = do
  binds' <- traverse (\(Tuple id v) -> Tuple id <$> liftExpr v) binds
  recBody' <- liftExpr recBody
  pure (NeutralExpr (LetRec goLvl binds' recBody'))

sanitizeIdent :: String -> String
sanitizeIdent s =
  String.replaceAll (Pattern "'") (Replacement "_prime_")
    (String.replaceAll (Pattern "$") (Replacement "_dollar_") s)

dedupBinders :: Array Binder -> Array Binder
dedupBinders collected =
  A.fromFoldable (List.reverse (foldl step { seen: Set.empty, acc: Nil } collected).acc)
  where
  step st b
    | Set.member b st.seen = st
    | otherwise = { seen: Set.insert b st.seen, acc: Cons b st.acc }

buildFvMapping :: Int -> Array Binder -> Array FvMapping
buildFvMapping freshBase = A.mapWithIndex \i (Tuple oldMb oldLvl) ->
  { oldMb
  , oldLvl
  , newId: Just (Ident ("_fv" <> show i))
  , newLvl: Level (freshBase + i)
  }

allCallsSaturated :: Level -> Int -> NeutralExpr -> Boolean
allCallsSaturated target arity = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local _ l | l == target ->
            A.length allArgs == arity && all go allArgs
          _ -> go head && all go allArgs
    other -> allNonShadowed target go other

allUncurriedCallsSaturated :: Level -> Int -> NeutralExpr -> Boolean
allUncurriedCallsSaturated target arity = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    UncurriedApp fn args -> case peel fn of
      Local _ l | l == target -> A.length args == arity && all go args
      _ -> go fn && all go args
    other -> allNonShadowed target go other

rewriteWorkerCalls
  :: Boolean -> Level -> Int -> NeutralExpr -> Array NeutralExpr -> NeutralExpr -> NeutralExpr
rewriteWorkerCalls isUncurried target arity workerVar extraArgs = go
  where
  rewriteCall fn args syntax = case peel fn of
    Local _ l
      | l == target
      , A.length args == arity ->
          case NEA.fromArray (extraArgs <> map go args) of
            Just neArgs -> NeutralExpr (App workerVar neArgs)
            Nothing -> NeutralExpr (map go syntax)
    _ -> NeutralExpr (map go syntax)
  go expr@(NeutralExpr syntax) = case syntax of
    UncurriedApp fn args | isUncurried -> rewriteCall fn args syntax
    App _ _ | not isUncurried ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        rewriteCall head allArgs syntax
    other -> mapNonShadowed target go other

anyCallShadows :: Level -> Set Level -> NeutralExpr -> Boolean
anyCallShadows target fvLevels = go false
  where
  go shadowed (NeutralExpr syntax) = case syntax of
    Local _ l -> shadowed && l == target
    other -> anyNonShadowedTracking target fvLevels shadowed go other

-- | Collect free local binders in left-to-right discovery order without
-- | quadratic array concatenation.
collectFreeLocals :: Set Level -> NeutralExpr -> Array Binder
collectFreeLocals initBound expr =
  dedupBinders (A.fromFoldable (List.reverse (go initBound expr Nil)))
  where
  addParams bound = foldl (\s (Tuple _ l) -> Set.insert l s) bound
  go bound (NeutralExpr syntax) acc = case syntax of
    Local mbId l -> if Set.member l bound then acc else Cons (Tuple mbId l) acc
    Let _ l val body -> go (Set.insert l bound) body (go bound val acc)
    EffectBind _ l val body -> go (Set.insert l bound) body (go bound val acc)
    Abs params body -> go (addParams bound (NEA.toArray params)) body acc
    UncurriedAbs params body -> go (addParams bound params) body acc
    UncurriedEffectAbs params body -> go (addParams bound params) body acc
    LetRec l binds body ->
      let
        bound' = Set.insert l bound
      in
        go bound' body (foldl (\a (Tuple _ v) -> go bound' v a) acc (NEA.toArray binds))
    other -> foldl (\a child -> go bound child a) acc other
