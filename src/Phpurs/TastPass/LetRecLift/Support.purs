-- | Shared state, binder utilities, substitution and saturation helpers for
-- | `LetRec` lifting and eta-expansion.
module Phpurs.TastPass.LetRecLift.Support
  ( Binder
  , FvMapping
  , LetFrame
  , LiftState
  , PureFrame(..)
  , allCallsSaturated
  , anyCallShadows
  , buildFvMapping
  , collectFlatApps
  , collectFreeLocals
  , countLevel
  , dedupBinders
  , descendLetRec
  , extractCheapLetFrames
  , flattenAbs
  , flattenWorker
  , isCheapPure
  , mapNonShadowed
  , maxLevel
  , peel
  , peelOuterTyped
  , renameLevelWithIdent
  , replaceLevelWithExpr
  , rewrapLetFrames
  , rewrapOuterTyped
  , sanitizeIdent
  ) where

import Prelude

import Control.Monad.State (State)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import PureScript.Backend.Optimizer.Convert (BackendBindingGroup)
import PureScript.Backend.Optimizer.CoreFn (ExprType, Ident(..), Literal(..), ModuleName)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level(..))
import PureScript.Backend.Optimizer.Syntax as Syn

type Binder = Tuple (Maybe Ident) Level

type LetFrame = { ident :: Maybe Ident, level :: Level, value :: NeutralExpr }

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

peelOuterTyped :: NeutralExpr -> Tuple (Array ExprType) NeutralExpr
peelOuterTyped (NeutralExpr (Typed ty inner)) =
  let
    Tuple tys core = peelOuterTyped inner
  in
    Tuple (A.cons ty tys) core
peelOuterTyped e = Tuple [] e

rewrapOuterTyped :: Array ExprType -> NeutralExpr -> NeutralExpr
rewrapOuterTyped tys e = foldr (\ty acc -> NeutralExpr (Typed ty acc)) e tys

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ inner)) = peel inner
peel (NeutralExpr (Syn.TypeApp inner _)) = peel inner
peel (NeutralExpr s) = s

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

collectFlatApps :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectFlatApps e = case peel e of
  App fn args ->
    let
      Tuple h earlier = collectFlatApps fn
    in
      Tuple h (earlier <> NEA.toArray args)
  _ -> Tuple e []

extractCheapLetFrames :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractCheapLetFrames expr = case peel expr of
  Let ident lvl val body | isCheapPure val ->
    let
      Tuple rest inner = extractCheapLetFrames body
    in
      Tuple (A.cons { ident, level: lvl, value: val } rest) inner
  _ -> Tuple [] expr

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

isCheapPure :: NeutralExpr -> Boolean
isCheapPure expr = case peel expr of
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
  ( foldl
      ( \acc b ->
          if Map.member b acc.seen then acc
          else { seen: Map.insert b unit acc.seen, list: A.snoc acc.list b }
      )
      { seen: Map.empty :: Map Binder Unit, list: [] }
      collected
  ).list

buildFvMapping :: Int -> Array Binder -> Array FvMapping
buildFvMapping freshBase = A.mapWithIndex \i (Tuple oldMb oldLvl) ->
  { oldMb
  , oldLvl
  , newId: Just (Ident ("_fv" <> show i))
  , newLvl: Level (freshBase + i)
  }

mapNonShadowed
  :: Level -> (NeutralExpr -> NeutralExpr) -> BackendSyntax NeutralExpr -> NeutralExpr
mapNonShadowed target go = case _ of
  Let ident l val body ->
    NeutralExpr (Let ident l (go val) (if l == target then body else go body))
  EffectBind ident l val body ->
    NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
  Abs params body ->
    NeutralExpr
      ( Abs params
          (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
      )
  UncurriedAbs params body ->
    NeutralExpr
      ( UncurriedAbs params
          (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
      )
  UncurriedEffectAbs params body ->
    NeutralExpr
      ( UncurriedEffectAbs params
          (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
      )
  LetRec l binds body ->
    if l == target then NeutralExpr (LetRec l binds body)
    else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
  other -> NeutralExpr (map go other)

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
    Let _ l val body -> go val && (l == target || go body)
    EffectBind _ l val body -> go val && (l == target || go body)
    Abs params body ->
      A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || go body
    UncurriedAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    UncurriedEffectAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    LetRec l binds body ->
      l == target || (all (\(Tuple _ v) -> go v) (NEA.toArray binds) && go body)
    other -> foldl (\acc child -> acc && go child) true other

anyCallShadows :: Level -> Set Level -> NeutralExpr -> Boolean
anyCallShadows target fvLevels = go false
  where
  go shadowed (NeutralExpr syntax) = case syntax of
    Local _ l -> shadowed && l == target
    Let _ l val body ->
      go shadowed val
        || (l /= target && go (shadowed || Set.member l fvLevels) body)
    EffectBind _ l val body ->
      go shadowed val
        || (l /= target && go (shadowed || Set.member l fvLevels) body)
    Abs params body ->
      let
        ps = NEA.toArray params
      in
        not (A.any (\(Tuple _ l) -> l == target) ps)
          && go (shadowed || A.any (\(Tuple _ l) -> Set.member l fvLevels) ps) body
    UncurriedAbs params body ->
      not (A.any (\(Tuple _ l) -> l == target) params)
        && go (shadowed || A.any (\(Tuple _ l) -> Set.member l fvLevels) params) body
    UncurriedEffectAbs params body ->
      not (A.any (\(Tuple _ l) -> l == target) params)
        && go (shadowed || A.any (\(Tuple _ l) -> Set.member l fvLevels) params) body
    LetRec l binds body ->
      if l == target then false
      else
        let
          sh' = shadowed || Set.member l fvLevels
        in
          any (\(Tuple _ v) -> go sh' v) (NEA.toArray binds) || go sh' body
    other -> foldl (\acc child -> acc || go shadowed child) false other

replaceLevelWithExpr :: Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
replaceLevelWithExpr target replacement = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == target -> replacement
    other -> mapNonShadowed target go other

renameLevelWithIdent :: Level -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr
renameLevelWithIdent old newId newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == old -> NeutralExpr (Local newId newLvl)
    other -> mapNonShadowed old go other

collectFreeLocals :: Set Level -> NeutralExpr -> Array Binder
collectFreeLocals initBound expr = dedupBinders (go initBound expr)
  where
  go bound (NeutralExpr syntax) = case syntax of
    Local mbId l -> if Set.member l bound then [] else [ Tuple mbId l ]
    Let _ l val body -> go bound val <> go (Set.insert l bound) body
    EffectBind _ l val body -> go bound val <> go (Set.insert l bound) body
    Abs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound (NEA.toArray params)
      in
        go bound' body
    UncurriedAbs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound params
      in
        go bound' body
    UncurriedEffectAbs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound params
      in
        go bound' body
    LetRec l binds body ->
      let
        bound' = Set.insert l bound
      in
        A.concatMap (\(Tuple _ v) -> go bound' v) (NEA.toArray binds) <> go bound' body
    other -> foldl (\acc child -> acc <> go bound child) [] other

countLevel :: Level -> NeutralExpr -> Int
countLevel target (NeutralExpr syntax) = case syntax of
  Local _ l -> if l == target then 1 else 0
  Let _ l val body ->
    countLevel target val + (if l == target then 0 else countLevel target body)
  EffectBind _ l val body ->
    countLevel target val + (if l == target then 0 else countLevel target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then 0 else countLevel target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then 0 else countLevel target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then 0 else countLevel target body
  LetRec l binds body ->
    if l == target then 0
    else foldl (\acc (Tuple _ v) -> acc + countLevel target v) 0 (NEA.toArray binds)
      + countLevel target body
  other -> foldl (\acc child -> acc + countLevel target child) 0 other

maxLevel :: NeutralExpr -> Int
maxLevel (NeutralExpr syntax) = case syntax of
  Local _ l -> unwrap l
  Let _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  EffectBind _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  Abs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 (NEA.toArray params)) (maxLevel body)
  UncurriedAbs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 params) (maxLevel body)
  UncurriedEffectAbs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 params) (maxLevel body)
  LetRec l binds body ->
    max (unwrap l)
      (max (foldl (\m (Tuple _ v) -> max m (maxLevel v)) 0 (NEA.toArray binds)) (maxLevel body))
  other -> foldl (\m child -> max m (maxLevel child)) 0 other
