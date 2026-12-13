-- | Same-module non-recursive call-site inlining for higher-order CPS
-- | continuations and static dictionary arguments, plus static dictionary field
-- | projection.
module Phpurs.TastPass.StaticSpec.NonRecInline
  ( inlineModule
  ) where

import Prelude

import Control.Monad.State (State, evalState, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (bounded, collectFlatApps, peel)
import Phpurs.TastPass.Common.Scope (maxLevel)
import Phpurs.TastPass.Simplify.Scope (freshenBindersM)
import Phpurs.TastPass.StaticSpec.Support
  ( ParamStage(..)
  , StagedFn
  , StaticDicts
  , collectAccessedLevels
  , collectCalledLevels
  , hasEffects
  , hasLetRec
  , instantiateStaged
  , isStaticDictRef
  , lookupStaticDictProp
  , peelStagedFn
  )
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident, Literal(..), ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))

type InlineCandidate =
  { fn :: StagedFn
  , calledIndices :: Set Int
  , dictIndices :: Set Int
  }

type InlineEnv =
  { modName :: ModuleName
  , dicts :: StaticDicts
  , candidates :: Map Ident InlineCandidate
  , branchProducers :: Map Ident StagedFn
  }

type InlineState =
  { inlines :: Int
  , nextLvl :: Int
  , changed :: Boolean
  }

inlineModule :: StaticDicts -> BackendModule -> { module_ :: BackendModule, changed :: Boolean }
inlineModule dicts mod =
  let
    candidates = collectCandidates dicts mod
    branchProducers = collectBranchProducers mod
    env = { modName: mod.name, dicts, candidates, branchProducers }
  in
    if Map.isEmpty candidates && Map.isEmpty dicts then { module_: mod, changed: false }
    else
      let
        res = foldl (rewriteGroup env) { groups: [], changed: false } mod.bindings
      in
        { module_: mod { bindings = res.groups }, changed: res.changed }

collectBranchProducers :: BackendModule -> Map Ident StagedFn
collectBranchProducers mod = foldl addGroup Map.empty mod.bindings
  where
  addGroup acc g
    | g.recursive = acc
    | otherwise = foldl addBinding acc g.bindings
  addBinding acc (Tuple ident expr) =
    let
      fn = peelStagedFn expr
    in
      if
        A.length fn.params >= 1 && isBranchOfCallbacks fn.body
          && bounded Budget.moduleBindings expr
          && not (hasEffects expr)
          && not (hasLetRec expr) then
        Map.insert ident fn acc
      else acc
  isBranchOfCallbacks e = case peel e of
    Branch ps d -> NEA.all (\(Pair _ b) -> isInlineCallback Set.empty b) ps
      && isInlineCallback Set.empty d
    Let _ _ _ b -> isBranchOfCallbacks b
    _ -> false

collectCandidates :: StaticDicts -> BackendModule -> Map Ident InlineCandidate
collectCandidates _ mod = foldl addGroup Map.empty mod.bindings
  where
  addGroup acc g
    | g.recursive = acc
    | otherwise = foldl addBinding acc g.bindings

  addBinding acc (Tuple ident expr) =
    if not (bounded Budget.proofNodes expr) then acc
    else
      let
        fn = peelStagedFn expr
        nParams = A.length fn.params
      in
        if nParams < 1 || nParams > Budget.letRecLiftMaxParams || hasEffects expr || hasLetRec expr then
          acc
        else
          let
            calledLvls = Set.unions
              ([ collectCalledLevels fn.body ] <> map stageCalled fn.stages)
            accessedLvls = Set.unions
              ([ collectAccessedLevels fn.body ] <> map stageAccessed fn.stages)
            calledIndices = indexSet calledLvls fn.params
            dictIndices = indexSet accessedLvls fn.params
          in
            if Set.isEmpty calledIndices && Set.isEmpty dictIndices then acc
            else Map.insert ident { fn, calledIndices, dictIndices } acc

  stageCalled = case _ of
    StageLet _ v -> collectCalledLevels v
    StageAbs _ -> Set.empty

  stageAccessed = case _ of
    StageLet _ v -> collectAccessedLevels v
    StageAbs _ -> Set.empty

  indexSet lvls params = Set.fromFoldable $ A.mapMaybe identity $
    A.mapWithIndex (\i (Tuple _ l) -> if Set.member l lvls then Just i else Nothing) params

rewriteGroup
  :: InlineEnv
  -> { groups :: Array { recursive :: Boolean, bindings :: Array (Tuple Ident NeutralExpr) }
     , changed :: Boolean
     }
  -> { recursive :: Boolean, bindings :: Array (Tuple Ident NeutralExpr) }
  -> { groups :: Array { recursive :: Boolean, bindings :: Array (Tuple Ident NeutralExpr) }
     , changed :: Boolean
     }
rewriteGroup env acc g =
  let
    step bAcc (Tuple ident expr) =
      if not (bounded Budget.scanNodes expr) then
        bAcc { bindings = A.snoc bAcc.bindings (Tuple ident expr) }
      else
        let
          st0 = { inlines: 0, nextLvl: maxLevel expr + 1, changed: false }
          Tuple expr' st1 = runState (rewriteExpr env ident Set.empty expr) st0
        in
          { bindings: A.snoc bAcc.bindings (Tuple ident expr')
          , changed: bAcc.changed || st1.changed
          }
    res = foldl step { bindings: [], changed: false } g.bindings
  in
    { groups: A.snoc acc.groups (g { bindings = res.bindings })
    , changed: acc.changed || res.changed
    }

rewriteExpr
  :: InlineEnv
  -> Ident
  -> Set Level
  -> NeutralExpr
  -> State InlineState NeutralExpr
rewriteExpr env selfIdent knownCbs expr@(NeutralExpr syntax) = case syntax of
  Let mbId lvl val body -> do
    val' <- maybeInlineProducer env selfIdent knownCbs lvl val body
    let known' = if isInlineCallback knownCbs val' then Set.insert lvl knownCbs else knownCbs
    body' <- rewriteExpr env selfIdent known' body
    pure (NeutralExpr (Let mbId lvl val' body'))
  App _ _ -> rewriteApp env selfIdent knownCbs expr
  Accessor target acc@(GetProp prop) -> do
    target' <- rewriteExpr env selfIdent knownCbs target
    tryProjectDict env selfIdent target' acc prop
  other -> NeutralExpr <$> traverse (rewriteExpr env selfIdent knownCbs) other

maybeInlineProducer
  :: InlineEnv
  -> Ident
  -> Set Level
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> State InlineState NeutralExpr
maybeInlineProducer env selfIdent knownCbs lvl val body = do
  val' <- rewriteExpr env selfIdent knownCbs val
  st <- get
  let Tuple head args = collectFlatApps val'
  case peel head of
    Var (Qualified (Just m) pIdent)
      | m == env.modName
      , pIdent /= selfIdent
      , st.inlines < Budget.workerLimit
      , Just prod <- Map.lookup pIdent env.branchProducers
      , A.length args == A.length prod.params
      , passedToCandidate env lvl body -> do
          let inst = instantiateStaged st.nextLvl prod args
          let nextLvl = max st.nextLvl (maxLevel inst + 1)
          modify_ \s -> s { inlines = s.inlines + 1, nextLvl = nextLvl, changed = true }
          pure inst
    _ -> pure val'

tryProjectDict
  :: InlineEnv
  -> Ident
  -> NeutralExpr
  -> BackendAccessor
  -> String
  -> State InlineState NeutralExpr
tryProjectDict env selfIdent target' acc prop = do
  st <- get
  case peel target' of
    Var (Qualified (Just m) d)
      | m == env.modName
      , d /= selfIdent
      , st.inlines < Budget.workerLimit
      , Just propExpr <- lookupStaticDictProp env.dicts d prop -> do
          let fresh = evalState (freshenBindersM propExpr) st.nextLvl
          let nextLvl = max st.nextLvl (maxLevel fresh + 1)
          modify_ \s -> s { inlines = s.inlines + 1, nextLvl = nextLvl, changed = true }
          pure fresh
    _ -> pure (NeutralExpr (Accessor target' acc))

rewriteApp
  :: InlineEnv
  -> Ident
  -> Set Level
  -> NeutralExpr
  -> State InlineState NeutralExpr
rewriteApp env selfIdent knownCbs expr = do
  let Tuple head rawArgs = collectFlatApps expr
  head' <- rewriteExpr env selfIdent knownCbs head
  args' <- traverse (rewriteExpr env selfIdent knownCbs) rawArgs
  st <- get
  case peel head' of
    Var (Qualified (Just m) fIdent)
      | m == env.modName
      , fIdent /= selfIdent
      , st.inlines < Budget.workerLimit
      , Just cand <- Map.lookup fIdent env.candidates
      , shouldInlineAtCall env.modName env.dicts knownCbs cand args' -> do
          let inst = instantiateStaged st.nextLvl cand.fn args'
          let nextLvl = max st.nextLvl (maxLevel inst + 1)
          modify_ \s -> s { inlines = s.inlines + 1, nextLvl = nextLvl, changed = true }
          pure inst
    _ -> pure case NEA.fromArray args' of
      Just ne -> NeutralExpr (App head' ne)
      Nothing -> head'

passedToCandidate :: InlineEnv -> Level -> NeutralExpr -> Boolean
passedToCandidate env target = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    App _ _ ->
      let
        Tuple head args = collectFlatApps expr
        matched = case peel head of
          Var (Qualified (Just m) fIdent)
            | m == env.modName
            , Just cand <- Map.lookup fIdent env.candidates ->
                any identity
                  ( A.mapWithIndex (\i a -> Set.member i cand.calledIndices && isLocal target a)
                      args
                  )
          _ -> false
      in
        matched || go head || any go args
    other -> any go other
  isLocal l e = case peel e of
    Local _ actual -> actual == l
    _ -> false

shouldInlineAtCall
  :: ModuleName -> StaticDicts -> Set Level -> InlineCandidate -> Array NeutralExpr -> Boolean
shouldInlineAtCall modName dicts knownCbs cand args =
  any identity (A.mapWithIndex matchArg args)
  where
  matchArg i arg =
    (Set.member i cand.calledIndices && isInlineCallback knownCbs arg)
      || (Set.member i cand.dictIndices && isStaticDictArg modName dicts arg)

isInlineCallback :: Set Level -> NeutralExpr -> Boolean
isInlineCallback knownCbs expr = case peel expr of
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  Local _ l -> Set.member l knownCbs
  Branch pairs def ->
    NEA.all (\(Pair _ b) -> isInlineCallback knownCbs b) pairs && isInlineCallback knownCbs def
  Let _ _ _ body -> isInlineCallback knownCbs body
  _ -> false

isStaticDictArg :: ModuleName -> StaticDicts -> NeutralExpr -> Boolean
isStaticDictArg modName dicts expr = case peel expr of
  Lit (LitRecord _) -> true
  _ -> isStaticDictRef modName dicts expr
