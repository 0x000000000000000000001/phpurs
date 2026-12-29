-- | Sequential 3-stage Release Post-PBO `Purlog.Demand` driver and shared
-- | Stage 2 helpers for the JS and `--no-cache` build paths.
module Main.Generate.PostPbo
  ( SyncHooks
  , GeneratePostPboEnv
  , FreshOpt
  , Stage1Js(..)
  , Stage2Js
  , finalizeWakeStage2
  , generateSequentialPostPbo
  , logAndMarkRestored
  , partitionStage1
  , stage1Name
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl, for_)
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error)
import Effect.Ref as Ref
import Main.Options (Options)
import Main.Prepare (Prepared)
import Phpurs.Analysis.PurlogDemand
  ( cachedPostPboStateFor
  , computePhpPostPboDemand
  , formatPostPboDemandStats
  , pruneBackendModule
  )
import Phpurs.Build.ModuleState
  ( ModuleState
  , TranslatedModule
  , printModuleState
  , publishModuleStateWithProfile
  , supportsEmission
  , withPostPboState
  )
import Phpurs.Build.PostPbo as PostPbo
import Phpurs.Build.Profile as Profile
import PureScript.Backend.Optimizer.Builder
  ( BuildEnv
  , BuildOptions
  , buildModulesWithObservationAndProfile
  )
import PureScript.Backend.Optimizer.Convert (BackendModule, OptimizationSteps)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName)
import PureScript.Backend.Optimizer.Semantics (OptimizationProfile(..))
import Purlog.Demand (DeclRef, DemandResult)

type SyncHooks =
  { load :: ModuleName -> Effect (Maybe ModuleState)
  , store :: ModuleState -> Effect Unit
  }

type GeneratePostPboEnv =
  { profile :: Profile.Profile
  , options :: Options
  , prepared :: Prepared
  , translateBackend :: Module Ann -> Map String Int -> BackendModule -> Effect TranslatedModule
  , logVerboseCodegen :: BackendModule -> Effect Unit
  , makeBuildOptions ::
      (BuildEnv -> Module Ann -> Aff (Maybe BackendModule))
      -> (BuildEnv -> Module Ann -> BackendModule -> OptimizationSteps -> Aff Unit)
      -> BuildOptions Aff
  , finalizeParallel ::
      SyncHooks
      -> Map String Int
      -> Array { state :: ModuleState, isFresh :: Boolean }
      -> Effect Unit
  }

type FreshOpt =
  { coreFnMod :: Module Ann
  , backendMod :: BackendModule
  }

data Stage1Js
  = Stage1Restored ModuleState
  | Stage1Fresh FreshOpt

type Stage2Js =
  { freshMap :: Map String FreshOpt
  , freshRefs :: Map String (Map String (Array DeclRef))
  , restoredMap :: Map String ModuleState
  , postPboDemand :: DemandResult
  }

generateSequentialPostPbo :: GeneratePostPboEnv -> List (Module Ann) -> Aff Unit
generateSequentialPostPbo env modules = do
  stage1Ref <- liftEffect $ Ref.new Nil
  let
    onSkip _ (Module m) = do
      let name = unwrap m.name
      restored <- Profile.measureAff env.profile "cache.load" name \_ ->
        env.prepared.cache.hooks.load m.name
      case restored of
        Just state
          | state.backend.name == m.name && supportsEmission env.options.emission state -> do
              liftEffect $ Ref.modify_ (Cons (Stage1Restored state)) stage1Ref
              pure (Just state.backend)
        _ -> do
          liftEffect $ Profile.beginOptimization env.profile name
          pure Nothing
    onCodegen _ coreFnMod backendMod _ = liftEffect do
      Profile.endOptimization env.profile
      Ref.modify_ (Cons (Stage1Fresh { coreFnMod, backendMod })) stage1Ref
  buildModulesWithObservationAndProfile
    Release
    Nothing
    (\_ _ _ -> pure unit)
    (env.makeBuildOptions onSkip onCodegen)
    modules
  entries <- liftEffect $ Array.reverse <<< Array.fromFoldable <$> Ref.read stage1Ref
  st2 <- solveAndWakeSequential env modules entries
  logAndMarkRestored env st2
  emitSequentialStage3 env entries st2

solveAndWakeSequential
  :: GeneratePostPboEnv -> List (Module Ann) -> Array Stage1Js -> Aff Stage2Js
solveAndWakeSequential env modules entries = do
  let
    orderedNames = map stage1Name entries
    { freshMap: freshMap0, restoredMap: restoredMap0 } = partitionStage1 entries
    freshPairs0 = map (\(Tuple n o) -> Tuple n o.backendMod) (Map.toUnfoldable freshMap0 :: Array _)
  freshRefs0 <- liftEffect $ PostPbo.extractFreshDeclRefs 1 freshPairs0
  let
    solved0 = PostPbo.solvePostPboAndWoken
      { mbMain: env.options.args.mbMainModule
      , orderedNames
      , baseFacts: env.prepared.demandFacts
      , foreignSources: env.prepared.foreignSources
      , freshRefs: freshRefs0
      , restoredRefs: map _.postPboDeclRefs restoredMap0
      , restoredStates: map PostPbo.cachedStateOf restoredMap0
      }
  if Array.null solved0.wokenNames then
    pure
      { freshMap: freshMap0
      , freshRefs: freshRefs0
      , restoredMap: restoredMap0
      , postPboDemand: solved0.demand
      }
  else do
    let
      wokenSet = Set.fromFoldable solved0.wokenNames
      restoredKept = Map.filterKeys (\k -> not (Set.member k wokenSet)) restoredMap0
      skipHeaders = Map.union (map _.backendMod freshMap0) (map _.backend restoredKept)
    wokenRef <- liftEffect $ Ref.new (Map.empty :: Map String FreshOpt)
    let
      onWakeSkip _ (Module m) = case Map.lookup (unwrap m.name) skipHeaders of
        Just bm -> pure (Just bm)
        Nothing -> do
          liftEffect $ Profile.beginOptimization env.profile (unwrap m.name)
          pure Nothing
      onWakeCodegen _ coreFnMod backendMod _ = liftEffect do
        Profile.endOptimization env.profile
        Ref.modify_ (Map.insert (unwrap backendMod.name) { coreFnMod, backendMod }) wokenRef
    buildModulesWithObservationAndProfile
      Release
      Nothing
      (\_ _ _ -> pure unit)
      (env.makeBuildOptions onWakeSkip onWakeCodegen)
      modules
    wokenOpt <- liftEffect $ Ref.read wokenRef
    finalizeWakeStage2 1 env orderedNames freshMap0 freshRefs0 restoredKept wokenOpt

emitSequentialStage3 :: GeneratePostPboEnv -> Array Stage1Js -> Stage2Js -> Aff Unit
emitSequentialStage3 env entries st2 =
  for_ (map stage1Name entries) \name -> case Map.lookup name st2.freshMap of
    Just opt -> do
      let pruned = pruneBackendModule st2.postPboDemand opt.coreFnMod opt.backendMod
      liftEffect $ env.logVerboseCodegen pruned.backendMod
      currentArities <- liftEffect $ Ref.read env.prepared.refs.globalAritiesRef
      translated <- liftEffect $ env.translateBackend pruned.coreFnMod currentArities
        pruned.backendMod
      when (not (Array.null translated.foreignErrors)) $
        throwError (error (String.joinWith "\n" translated.foreignErrors))
      st0 <- liftEffect $ Profile.measurePure env.profile "print" name \_ ->
        printModuleState env.options.emission translated
      let
        rawRefs = fromMaybe Map.empty (Map.lookup name st2.freshRefs)
        state = withPostPboState opt.backendMod rawRefs
          (cachedPostPboStateFor st2.postPboDemand name)
          st0
      publishModuleStateWithProfile env.profile env.options.emission env.options.outputDir
        env.prepared.refs
        state
      Profile.measureAff env.profile "cache.store" name \_ -> env.prepared.cache.hooks.store state
    Nothing -> case Map.lookup name st2.restoredMap of
      Just st -> publishModuleStateWithProfile env.profile env.options.emission
        env.options.outputDir
        env.prepared.refs
        st
      Nothing -> throwError (error ("Missing Post-PBO JS module state for " <> name))

finalizeWakeStage2
  :: Int
  -> GeneratePostPboEnv
  -> Array String
  -> Map String FreshOpt
  -> Map String (Map String (Array DeclRef))
  -> Map String ModuleState
  -> Map String FreshOpt
  -> Aff Stage2Js
finalizeWakeStage2 jobs env orderedNames freshMap0 freshRefs0 restoredKept wokenOpt = do
  let wokenPairs = map (\(Tuple n o) -> Tuple n o.backendMod) (Map.toUnfoldable wokenOpt :: Array _)
  wokenRefs <- liftEffect $ PostPbo.extractFreshDeclRefs jobs wokenPairs
  let
    freshMap1 = Map.union wokenOpt freshMap0
    freshRefs1 = Map.union wokenRefs freshRefs0
    restoredRefs1 = map _.postPboDeclRefs restoredKept
    postPboDemand1 = computePhpPostPboDemand env.options.args.mbMainModule orderedNames
      env.prepared.demandFacts
      env.prepared.foreignSources
      (Map.union freshRefs1 restoredRefs1)
  pure
    { freshMap: freshMap1
    , freshRefs: freshRefs1
    , restoredMap: restoredKept
    , postPboDemand: postPboDemand1
    }

logAndMarkRestored :: GeneratePostPboEnv -> Stage2Js -> Aff Unit
logAndMarkRestored env st2 = do
  when (st2.postPboDemand.enabled && (env.options.verbose || env.options.profileBuild))
    $ liftEffect
    $ Console.error (formatPostPboDemandStats st2.postPboDemand)
  liftEffect $ for_ (Array.fromFoldable (Map.values st2.restoredMap)) \st ->
    Profile.restoredModule env.profile (unwrap st.backend.name)

stage1Name :: Stage1Js -> String
stage1Name = case _ of
  Stage1Restored st -> unwrap st.backend.name
  Stage1Fresh o -> unwrap o.backendMod.name

partitionStage1
  :: Array Stage1Js -> { freshMap :: Map String FreshOpt, restoredMap :: Map String ModuleState }
partitionStage1 = foldl step { freshMap: Map.empty, restoredMap: Map.empty }
  where
  step acc = case _ of
    Stage1Restored st -> acc
      { restoredMap = Map.insert (unwrap st.backend.name) st acc.restoredMap }
    Stage1Fresh o -> acc { freshMap = Map.insert (unwrap o.backendMod.name) o acc.freshMap }
