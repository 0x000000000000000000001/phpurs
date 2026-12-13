-- | Shared staged-function peeling, static record dictionary extraction,
-- | purity checks, and capture-avoiding instantiation for `StaticSpec`.
module Phpurs.TastPass.StaticSpec.Support
  ( ParamStage(..)
  , StagedFn
  , StaticDict
  , StaticDicts
  , collectAccessedLevels
  , collectCalledLevels
  , collectStaticDicts
  , hasEffects
  , hasLetRec
  , instantiateStaged
  , isStaticDictRef
  , lookupStaticDictProp
  , peelStagedFn
  ) where

import Prelude

import Control.Monad.State (State, evalState, get, modify_)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , LetFrame
  , bounded
  , extractLetFrames
  , peel
  , rewrapLetFrames
  )
import Phpurs.TastPass.Common.Scope (replaceLevelWithExpr)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident, Literal(..), ModuleName, Prop(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level(..))

data ParamStage
  = StageAbs (Array Binder)
  | StageLet Binder NeutralExpr

type StagedFn =
  { stages :: Array ParamStage
  , params :: Array Binder
  , body :: NeutralExpr
  }

type StaticDict =
  { frames :: Array LetFrame
  , props :: Array (Prop NeutralExpr)
  }

type StaticDicts = Map Ident StaticDict

peelStagedFn :: NeutralExpr -> StagedFn
peelStagedFn = go [] []
  where
  go stages params expr = case peel expr of
    Abs ps body ->
      let
        arr = NEA.toArray ps
      in
        go (A.snoc stages (StageAbs arr)) (params <> arr) body
    UncurriedAbs ps body ->
      go (A.snoc stages (StageAbs ps)) (params <> ps) body
    Let ident lvl val body | not (hasEffects val) && not (hasLetRec val) ->
      go (A.snoc stages (StageLet (Tuple ident lvl) val)) params body
    _ -> { stages, params, body: expr }

hasEffects :: NeutralExpr -> Boolean
hasEffects (NeutralExpr syntax) = case syntax of
  EffectBind _ _ _ _ -> true
  EffectPure _ -> true
  EffectDefer _ -> true
  PrimEffect _ -> true
  UncurriedEffectAbs _ _ -> true
  UncurriedEffectApp _ _ -> true
  other -> any hasEffects other

hasLetRec :: NeutralExpr -> Boolean
hasLetRec (NeutralExpr syntax) = case syntax of
  LetRec _ _ _ -> true
  other -> any hasLetRec other

collectStaticDicts :: BackendModule -> StaticDicts
collectStaticDicts mod = foldl addGroup Map.empty mod.bindings
  where
  addGroup acc g
    | g.recursive = acc
    | otherwise = foldl addBinding acc g.bindings

  addBinding acc (Tuple ident expr) =
    if not (bounded Budget.scanNodes expr) || hasEffects expr || hasLetRec expr then acc
    else
      let
        Tuple frames inner = extractLetFrames expr
      in
        case peel inner of
          Lit (LitRecord props)
            | not (A.null props)
            , all (\f -> not (hasEffects f.value)) frames ->
                Map.insert ident { frames, props } acc
          _ -> acc

isStaticDictRef :: ModuleName -> StaticDicts -> NeutralExpr -> Boolean
isStaticDictRef modName dicts expr = case peel expr of
  Var (Qualified (Just m) i) -> m == modName && Map.member i dicts
  _ -> false

lookupStaticDictProp :: StaticDicts -> Ident -> String -> Maybe NeutralExpr
lookupStaticDictProp dicts ident prop = do
  dict <- Map.lookup ident dicts
  Prop _ val <- A.find (\(Prop k _) -> k == prop) dict.props
  let wrapped = rewrapLetFrames dict.frames val
  if bounded Budget.inlineBody wrapped then Just wrapped else Nothing

collectCalledLevels :: NeutralExpr -> Set Level
collectCalledLevels (NeutralExpr syntax) = case syntax of
  App fn args ->
    let
      headSet = case peel fn of
        Local _ l -> Set.singleton l
        _ -> Set.empty
    in
      Set.unions ([ headSet, collectCalledLevels fn ] <> map collectCalledLevels (NEA.toArray args))
  UncurriedApp fn args ->
    let
      headSet = case peel fn of
        Local _ l -> Set.singleton l
        _ -> Set.empty
    in
      Set.unions ([ headSet, collectCalledLevels fn ] <> map collectCalledLevels args)
  other -> foldl (\acc c -> Set.union acc (collectCalledLevels c)) Set.empty other

collectAccessedLevels :: NeutralExpr -> Set Level
collectAccessedLevels (NeutralExpr syntax) = case syntax of
  Accessor target (GetProp _) ->
    let
      headSet = case peel target of
        Local _ l -> Set.singleton l
        _ -> Set.empty
    in
      Set.union headSet (collectAccessedLevels target)
  other -> foldl (\acc c -> Set.union acc (collectAccessedLevels c)) Set.empty other

-- | Instantiate a staged function with `args`, alpha-freshening all callee
-- | binders starting from `startLvl` so caller variables can never be captured.
instantiateStaged :: Int -> StagedFn -> Array NeutralExpr -> NeutralExpr
instantiateStaged startLvl fn args = evalState (goStages Map.empty fn.stages args) startLvl
  where
  goStages :: Map Binder Level -> Array ParamStage -> Array NeutralExpr -> State Int NeutralExpr
  goStages env stages remArgs = case A.uncons stages of
    Nothing -> do
      body' <- renameExpr env fn.body
      pure case NEA.fromArray remArgs of
        Just ne -> NeutralExpr (App body' ne)
        Nothing -> body'
    Just { head: StageLet b@(Tuple mbId _oldLvl) val, tail } -> do
      val' <- renameExpr env val
      l' <- freshLvl
      rest <- goStages (Map.insert b l' env) tail remArgs
      pure (NeutralExpr (Let mbId l' val' rest))
    Just { head: StageAbs bs, tail } -> do
      let k = min (A.length bs) (A.length remArgs)
      let supplied = A.take k bs
      let leftover = A.drop k bs
      Tuple env1 letPairs <- bindSupplied env supplied (A.take k remArgs)
      if A.null leftover then do
        rest <- goStages env1 tail (A.drop k remArgs)
        pure (applyBoundArgs letPairs rest)
      else do
        Tuple env2 remFresh <- freshenAll env1 leftover
        rest <- goStages env2 tail []
        let
          absNode = case NEA.fromArray remFresh of
            Just ne -> NeutralExpr (Abs ne rest)
            Nothing -> rest
        pure (applyBoundArgs letPairs absNode)

  bindSupplied env bs xs = goBind env (A.zip bs xs) []
    where
    goBind cur pairs acc = case A.uncons pairs of
      Nothing -> pure (Tuple cur acc)
      Just { head: Tuple b arg, tail } -> do
        Tuple cur' b' <- freshenPair cur b
        goBind cur' tail (A.snoc acc (Tuple b' arg))

  applyBoundArgs pairs inner =
    foldr
      ( \(Tuple (Tuple mbId l) v) acc -> case peel v of
          Var _ -> replaceLevelWithExpr l v acc
          _ -> NeutralExpr (Let mbId l v acc)
      )
      inner
      pairs

freshLvl :: State Int Level
freshLvl = do
  n <- get
  modify_ (_ + 1)
  pure (Level n)

freshenPair :: Map Binder Level -> Binder -> State Int (Tuple (Map Binder Level) Binder)
freshenPair env b@(Tuple mbId _) = do
  l' <- freshLvl
  pure (Tuple (Map.insert b l' env) (Tuple mbId l'))

freshenAll
  :: Map Binder Level -> Array Binder -> State Int (Tuple (Map Binder Level) (Array Binder))
freshenAll env bs = goF env bs []
  where
  goF cur arr acc = case A.uncons arr of
    Nothing -> pure (Tuple cur acc)
    Just { head: b, tail } -> do
      Tuple cur' b' <- freshenPair cur b
      goF cur' tail (A.snoc acc b')

renameExpr :: Map Binder Level -> NeutralExpr -> State Int NeutralExpr
renameExpr env expr@(NeutralExpr syntax) = case syntax of
  Local mbId l -> case Map.lookup (Tuple mbId l) env of
    Just l' -> pure (NeutralExpr (Local mbId l'))
    Nothing -> pure expr
  Let mbId l v b -> do
    v' <- renameExpr env v
    l' <- freshLvl
    b' <- renameExpr (Map.insert (Tuple mbId l) l' env) b
    pure (NeutralExpr (Let mbId l' v' b'))
  EffectBind mbId l v b -> do
    v' <- renameExpr env v
    l' <- freshLvl
    b' <- renameExpr (Map.insert (Tuple mbId l) l' env) b
    pure (NeutralExpr (EffectBind mbId l' v' b'))
  Abs ps b -> do
    Tuple env' ps' <- freshenAll env (NEA.toArray ps)
    b' <- renameExpr env' b
    pure case NEA.fromArray ps' of
      Just ne -> NeutralExpr (Abs ne b')
      Nothing -> b'
  UncurriedAbs ps b -> do
    Tuple env' ps' <- freshenAll env ps
    b' <- renameExpr env' b
    pure (NeutralExpr (UncurriedAbs ps' b'))
  UncurriedEffectAbs ps b -> do
    Tuple env' ps' <- freshenAll env ps
    b' <- renameExpr env' b
    pure (NeutralExpr (UncurriedEffectAbs ps' b'))
  LetRec l binds b -> do
    l' <- freshLvl
    let
      env' = foldl (\acc (Tuple id _) -> Map.insert (Tuple (Just id) l) l' acc) env
        (NEA.toArray binds)
    binds' <- traverse (\(Tuple id v) -> Tuple id <$> renameExpr env' v) binds
    b' <- renameExpr env' b
    pure (NeutralExpr (LetRec l' binds' b'))
  other -> NeutralExpr <$> traverse (renameExpr env) other
