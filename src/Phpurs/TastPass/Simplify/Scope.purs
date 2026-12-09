-- | Lexical scope queries, capture-avoiding traversals and binder freshening
-- | shared across TAST simplification rules.
module Phpurs.TastPass.Simplify.Scope
  ( allUsesAreSaturatedCalls
  , allUsesAreSaturatedUncurriedCalls
  , bindsLevel
  , countLevel
  , freeLevels
  , freshLevel
  , freshenBindersM
  , isAtomicSafe
  , mapNonShadowed
  , maxLevel
  , renameLevel
  , traverseNonShadowed
  ) where

import Prelude

import Control.Monad.State (State, get, modify_)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Simplify.Support (collectFlatApps, peel)
import PureScript.Backend.Optimizer.CoreFn (Ident, Literal(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))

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

traverseNonShadowed
  :: forall m
   . Applicative m
  => Level
  -> (NeutralExpr -> m NeutralExpr)
  -> BackendSyntax NeutralExpr
  -> m NeutralExpr
traverseNonShadowed target go = case _ of
  Let ident l v b ->
    (\v' b' -> NeutralExpr (Let ident l v' b'))
      <$> go v
      <*> (if l == target then pure b else go b)
  EffectBind ident l v b ->
    (\v' b' -> NeutralExpr (EffectBind ident l v' b'))
      <$> go v
      <*> (if l == target then pure b else go b)
  Abs params b ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then
      pure (NeutralExpr (Abs params b))
    else (\b' -> NeutralExpr (Abs params b')) <$> go b
  UncurriedAbs params b ->
    if A.any (\(Tuple _ l) -> l == target) params then
      pure (NeutralExpr (UncurriedAbs params b))
    else (\b' -> NeutralExpr (UncurriedAbs params b')) <$> go b
  UncurriedEffectAbs params b ->
    if A.any (\(Tuple _ l) -> l == target) params then
      pure (NeutralExpr (UncurriedEffectAbs params b))
    else (\b' -> NeutralExpr (UncurriedEffectAbs params b')) <$> go b
  LetRec l binds b ->
    if l == target then pure (NeutralExpr (LetRec l binds b))
    else
      (\binds' b' -> NeutralExpr (LetRec l binds' b'))
        <$> traverse (\(Tuple id v) -> Tuple id <$> go v) binds
        <*> go b
  other -> NeutralExpr <$> traverse go other

renameLevel :: Level -> Level -> NeutralExpr -> NeutralExpr
renameLevel oldLvl newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local id l -> NeutralExpr (Local id (if l == oldLvl then newLvl else l))
    other -> mapNonShadowed oldLvl go other

freshLevel :: State Int Level
freshLevel = do
  n <- get
  modify_ (_ + 1)
  pure (Level n)

freshenPair
  :: Map Level Level
  -> Tuple (Maybe Ident) Level
  -> State Int (Tuple (Map Level Level) (Tuple (Maybe Ident) Level))
freshenPair env (Tuple mbId l) = do
  l' <- freshLevel
  pure (Tuple (Map.insert l l' env) (Tuple mbId l'))

freshenBindersArr
  :: Map Level Level
  -> Array (Tuple (Maybe Ident) Level)
  -> State Int (Tuple (Map Level Level) (Array (Tuple (Maybe Ident) Level)))
freshenBindersArr env = foldl goPair (pure (Tuple env []))
  where
  goPair accM b = do
    Tuple e acc <- accM
    Tuple e' b' <- freshenPair e b
    pure (Tuple e' (A.snoc acc b'))

-- | Alpha-rename all binders introduced inside an expression to fresh levels
-- | using a monotonic `State Int` counter so multiple inlined copies never collide.
freshenBindersM :: NeutralExpr -> State Int NeutralExpr
freshenBindersM = go Map.empty
  where
  go :: Map Level Level -> NeutralExpr -> State Int NeutralExpr
  go env (NeutralExpr syntax) = case syntax of
    Local mbId l ->
      case Map.lookup l env of
        Just l' -> pure (NeutralExpr (Local mbId l'))
        Nothing -> pure (NeutralExpr (Local mbId l))
    Let ident l v b -> do
      v' <- go env v
      l' <- freshLevel
      b' <- go (Map.insert l l' env) b
      pure (NeutralExpr (Let ident l' v' b'))
    EffectBind ident l v b -> do
      v' <- go env v
      l' <- freshLevel
      b' <- go (Map.insert l l' env) b
      pure (NeutralExpr (EffectBind ident l' v' b'))
    Abs params b -> do
      Tuple env' ps' <- freshenBindersArr env (NEA.toArray params)
      b' <- go env' b
      case NEA.fromArray ps' of
        Just nePs -> pure (NeutralExpr (Abs nePs b'))
        Nothing -> pure (NeutralExpr (Abs params b'))
    UncurriedAbs params b -> do
      Tuple env' ps' <- freshenBindersArr env params
      b' <- go env' b
      pure (NeutralExpr (UncurriedAbs ps' b'))
    UncurriedEffectAbs params b -> do
      Tuple env' ps' <- freshenBindersArr env params
      b' <- go env' b
      pure (NeutralExpr (UncurriedEffectAbs ps' b'))
    LetRec l binds b -> do
      l' <- freshLevel
      let env' = Map.insert l l' env
      binds' <- traverse (\(Tuple id v) -> Tuple id <$> go env' v) binds
      b' <- go env' b
      pure (NeutralExpr (LetRec l' binds' b'))
    other -> NeutralExpr <$> traverse (go env) other

allUsesAreSaturatedCalls :: Level -> Int -> Set Level -> NeutralExpr -> Boolean
allUsesAreSaturatedCalls target minArity repFvs = go false
  where
  go shadowed expr@(NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App _ _
      | Tuple head callArgs <- collectFlatApps expr
      , Local _ l <- peel head
      , l == target ->
          not shadowed
            && A.length callArgs >= minArity
            && A.all (go shadowed) callArgs
    Let _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    EffectBind _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    Abs params b ->
      let
        ps = NEA.toArray params
      in
        A.any (\(Tuple _ l) -> l == target) ps
          || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) ps) b
    UncurriedAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    UncurriedEffectAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    LetRec l binds b ->
      if l == target then true
      else
        let
          sh' = shadowed || Set.member l repFvs
        in
          A.all (\(Tuple _ v) -> go sh' v) (NEA.toArray binds) && go sh' b
    other -> foldl (\acc child -> acc && go shadowed child) true other

allUsesAreSaturatedUncurriedCalls :: Level -> Int -> Set Level -> NeutralExpr -> Boolean
allUsesAreSaturatedUncurriedCalls target exactArity repFvs = go false
  where
  go shadowed (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    UncurriedApp fn callArgs
      | Local _ l <- peel fn
      , l == target ->
          not shadowed
            && A.length callArgs == exactArity
            && A.all (go shadowed) callArgs
    Let _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    EffectBind _ l v b ->
      go shadowed v && (l == target || go (shadowed || Set.member l repFvs) b)
    Abs params b ->
      let
        ps = NEA.toArray params
      in
        A.any (\(Tuple _ l) -> l == target) ps
          || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) ps) b
    UncurriedAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    UncurriedEffectAbs params b ->
      A.any (\(Tuple _ l) -> l == target) params
        || go (shadowed || A.any (\(Tuple _ l) -> Set.member l repFvs) params) b
    LetRec l binds b ->
      if l == target then true
      else
        let
          sh' = shadowed || Set.member l repFvs
        in
          A.all (\(Tuple _ v) -> go sh' v) (NEA.toArray binds) && go sh' b
    other -> foldl (\acc child -> acc && go shadowed child) true other

isAtomicSafe :: NeutralExpr -> NeutralExpr -> Boolean
isAtomicSafe e body = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitChar _) -> true
  Lit (LitString _) -> true
  Local _ l -> not (bindsLevel l body)
  _ -> false

bindsLevel :: Level -> NeutralExpr -> Boolean
bindsLevel target (NeutralExpr syntax) = case syntax of
  Let _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  EffectBind _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  Abs params body -> A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || bindsLevel target
    body
  UncurriedAbs params body -> A.any (\(Tuple _ l) -> l == target) params || bindsLevel target body
  UncurriedEffectAbs params body -> A.any (\(Tuple _ l) -> l == target) params || bindsLevel target
    body
  LetRec l binds body ->
    l == target || A.any (\(Tuple _ v) -> bindsLevel target v) (NEA.toArray binds) || bindsLevel
      target
      body
  other -> foldl (\acc child -> acc || bindsLevel target child) false other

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

freeLevels :: NeutralExpr -> Set Level
freeLevels = go Set.empty
  where
  go bound (NeutralExpr syntax) = case syntax of
    Local _ l -> if Set.member l bound then Set.empty else Set.singleton l
    Let _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
    EffectBind _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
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
        Set.union
          (foldl (\s (Tuple _ v) -> Set.union s (go bound' v)) Set.empty (NEA.toArray binds))
          (go bound' body)
    other -> foldl (\s child -> Set.union s (go bound child)) Set.empty other
