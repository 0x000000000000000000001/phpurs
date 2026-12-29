-- | Parallel 3-stage Release Post-PBO `Purlog.Demand` driver for `--no-cache`
-- | native runs and parallel sync-cache builds.
module Main.Generate.PostPbo.Parallel (generateParallelPostPbo) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldM, foldl, for_)
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, runAff_, throwError)
import Effect.Class (liftEffect)
import Effect.Exception (error, message, throwException)
import Effect.Ref as Ref
import Main.Generate.PostPbo
  ( FreshOpt
  , GeneratePostPboEnv
  , Stage1Js(..)
  , Stage2Js
  , SyncHooks
  , finalizeWakeStage2
  , logAndMarkRestored
  , partitionStage1
  , stage1Name
  )
import Phpurs.Analysis.PurlogDemand
  ( CachedPostPboState
  , cachedPostPboStateFor
  , pruneBackendModule
  )
import Phpurs.Build.FileEmission as FileEmission
import Phpurs.Build.ModuleState
  ( ModuleState
  , TranslatedModule
  , printModuleState
  , supportsEmission
  , withPostPboState
  )
import Phpurs.Build.OutputManifest (rememberOutput)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.PostPbo as PostPbo
import Phpurs.Build.Profile as Profile
import PureScript.Backend.Optimizer.Builder
  ( JobScheduler
  , buildModulesParallelWithBindingLookupAndProfile
  )
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName)
import PureScript.Backend.Optimizer.Semantics (OptimizationProfile(..))
import Purlog.Demand (DeclRef)

type FreshReady =
  { tr :: TranslatedModule
  , unprunedBackend :: BackendModule
  , postPboDeclRefs :: Map String (Array DeclRef)
  , postPboState :: CachedPostPboState
  }

data ReadyJs
  = ReadyRestored ModuleState
  | ReadyFresh FreshReady

generateParallelPostPbo
  :: Int -> SyncHooks -> GeneratePostPboEnv -> List (Module Ann) -> Aff Unit
generateParallelPostPbo jobs syncHooks env modules = do
  preloaded <- liftEffect $ preloadRestoredDeferred env syncHooks modules
  pboPool <- liftEffect $ Parallel.newJobPool jobs
  stage1Ref <- liftEffect $ Ref.new Nil
  let
    scheduler = makePboOnlyScheduler env pboPool
    onReuse _ _ backendMod = liftEffect case Map.lookup backendMod.name preloaded.states of
      Just st -> Ref.modify_ (Cons (Stage1Restored st)) stage1Ref
      Nothing -> pure unit
    onCodegen _ coreFnMod backendMod _ = liftEffect $
      Ref.modify_ (Cons (Stage1Fresh { coreFnMod, backendMod })) stage1Ref
  buildModulesParallelWithBindingLookupAndProfile
    Release
    Nothing
    preloaded.headers
    Map.empty
    pure
    Nothing
    Nothing
    onReuse
    { jobs, scheduler, onStats: Nothing }
    (env.makeBuildOptions (\_ _ -> pure Nothing) onCodegen)
    modules
  entries <- liftEffect $ Array.reverse <<< Array.fromFoldable <$> Ref.read stage1Ref
  st2 <- solveAndWakeParallel jobs env modules entries
  logAndMarkRestored env st2
  emitParallelStage3 jobs syncHooks env entries st2

preloadRestoredDeferred
  :: GeneratePostPboEnv
  -> SyncHooks
  -> List (Module Ann)
  -> Effect { headers :: Map String BackendModule, states :: Map ModuleName ModuleState }
preloadRestoredDeferred env syncHooks modules =
  foldM step { headers: Map.empty, states: Map.empty } modules
  where
  step acc (Module m) = do
    let name = unwrap m.name
    mbState <- Profile.measureEffect env.profile "cache.load" name (syncHooks.load m.name)
    case mbState of
      Just st | st.backend.name == m.name && supportsEmission env.options.emission st ->
        pure
          { headers: Map.insert name st.backend acc.headers
          , states: Map.insert m.name st acc.states
          }
      _ -> pure acc

makePboOnlyScheduler :: GeneratePostPboEnv -> Parallel.JobPool -> JobScheduler Aff
makePboOnlyScheduler env pool =
  { fork: \task -> liftEffect $ Parallel.forkRaw pool $ runAff_
      ( case _ of
          Left err -> Parallel.failJob pool (message err)
          Right job -> do
            when (Profile.enabled env.profile && not job.cached) $
              Profile.recordOptimization env.profile (unwrap job.backendMod.name) job.attemptMillis
            Parallel.completeJob pool job
      )
      (task unit)
  , await: liftEffect $ Parallel.awaitJob pool
  }

solveAndWakeParallel
  :: Int -> GeneratePostPboEnv -> List (Module Ann) -> Array Stage1Js -> Aff Stage2Js
solveAndWakeParallel jobs env modules entries = do
  let
    orderedNames = map stage1Name entries
    { freshMap: freshMap0, restoredMap: restoredMap0 } = partitionStage1 entries
    freshPairs0 = map (\(Tuple n o) -> Tuple n o.backendMod) (Map.toUnfoldable freshMap0 :: Array _)
  freshRefs0 <- liftEffect $ PostPbo.extractFreshDeclRefs jobs freshPairs0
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
      wakeJobs = max 1 (min jobs (Array.length solved0.wokenNames))
    wakePool <- liftEffect $ Parallel.newJobPool wakeJobs
    wokenRef <- liftEffect $ Ref.new (Map.empty :: Map String FreshOpt)
    let
      onWakeCodegen _ coreFnMod backendMod _ = liftEffect $
        Ref.modify_ (Map.insert (unwrap backendMod.name) { coreFnMod, backendMod }) wokenRef
    buildModulesParallelWithBindingLookupAndProfile
      Release
      Nothing
      skipHeaders
      Map.empty
      pure
      Nothing
      Nothing
      (\_ _ _ -> pure unit)
      { jobs: wakeJobs, scheduler: makePboOnlyScheduler env wakePool, onStats: Nothing }
      ( env.makeBuildOptions (\_ (Module m) -> pure (Map.lookup (unwrap m.name) skipHeaders))
          onWakeCodegen
      )
      modules
    wokenOpt <- liftEffect $ Ref.read wokenRef
    finalizeWakeStage2 jobs env orderedNames freshMap0 freshRefs0 restoredKept wokenOpt

emitParallelStage3
  :: Int -> SyncHooks -> GeneratePostPboEnv -> Array Stage1Js -> Stage2Js -> Aff Unit
emitParallelStage3 jobs syncHooks env entries st2 = do
  emittedResult <- liftEffect do
    let
      orderedNames = map stage1Name entries
      prunedInOrder = Array.mapMaybe
        ( \name -> map
            ( \opt ->
                { name
                , opt
                , pruned: pruneBackendModule st2.postPboDemand opt.coreFnMod opt.backendMod
                }
            )
            (Map.lookup name st2.freshMap)
        )
        orderedNames
    for_ prunedInOrder \item -> env.logVerboseCodegen item.pruned.backendMod
    translatedPairs <-
      if Array.length prunedInOrder <= 1 then traverse (translateOne env st2) prunedInOrder
      else Parallel.parMapEffect (min jobs (Array.length prunedInOrder)) (translateOne env st2)
        prunedInOrder
    let
      translatedMap = Map.fromFoldable translatedPairs
      resolved = resolveReadyCanonical orderedNames translatedMap st2.restoredMap
    if not (Array.null resolved.errors) then
      pure (Just (String.joinWith "\n" resolved.errors))
    else do
      emitted <- Parallel.parMapEffect jobs (emitOneJs env) resolved.entries
      env.finalizeParallel syncHooks resolved.arities emitted
      pure Nothing
  case emittedResult of
    Just errMsg -> throwError (error errMsg)
    Nothing -> pure unit

translateOne
  :: GeneratePostPboEnv
  -> Stage2Js
  -> { name :: String
     , opt :: FreshOpt
     , pruned :: { coreFnMod :: Module Ann, backendMod :: BackendModule }
     }
  -> Effect (Tuple String FreshReady)
translateOne env st2 item = do
  tr <- env.translateBackend item.pruned.coreFnMod Map.empty item.pruned.backendMod
  pure $ Tuple item.name
    { tr
    , unprunedBackend: item.opt.backendMod
    , postPboDeclRefs: fromMaybe Map.empty (Map.lookup item.name st2.freshRefs)
    , postPboState: cachedPostPboStateFor st2.postPboDemand item.name
    }

resolveReadyCanonical
  :: Array String
  -> Map String FreshReady
  -> Map String ModuleState
  -> { entries :: Array ReadyJs, arities :: Map String Int, errors :: Array String }
resolveReadyCanonical orderedNames freshMap restoredMap =
  let
    init = foldl step { rev: Nil, arities: Map.empty, errors: [] } orderedNames
  in
    { entries: Array.reverse (Array.fromFoldable init.rev)
    , arities: init.arities
    , errors: init.errors
    }
  where
  step acc name
    | not (Array.null acc.errors) = acc
    | otherwise = case Map.lookup name freshMap of
        Just f ->
          if not (Array.null f.tr.foreignErrors) then acc { errors = f.tr.foreignErrors }
          else
            let
              allArities = Map.union f.tr.arities acc.arities
            in
              { rev: Cons (ReadyFresh (f { tr = f.tr { allArities = allArities } })) acc.rev
              , arities: allArities
              , errors: []
              }
        Nothing -> case Map.lookup name restoredMap of
          Just st ->
            { rev: Cons (ReadyRestored st) acc.rev
            , arities: Map.union st.arities acc.arities
            , errors: []
            }
          Nothing -> acc { errors = [ "Missing Post-PBO parallel entry for " <> name ] }

emitOneJs :: GeneratePostPboEnv -> ReadyJs -> Effect { state :: ModuleState, isFresh :: Boolean }
emitOneJs env entry = do
  Tuple state isFresh <- case entry of
    ReadyRestored st -> pure (Tuple st false)
    ReadyFresh f -> do
      let modName = unwrap f.tr.backend.name
      st0 <- Profile.measurePure env.profile "print" modName \_ ->
        printModuleState env.options.emission f.tr
      let
        st = withPostPboState f.unprunedBackend f.postPboDeclRefs f.postPboState st0
      pure (Tuple st true)
  unless (supportsEmission env.options.emission state) $
    throwException (error "Incomplete PHP module state")
  let modName = unwrap state.backend.name
  when env.options.emission.emitModules case state.modularPhp of
    Just code -> do
      Ref.modify_ (Map.insert state.backend.name code) env.prepared.refs.modularCodeRef
      let
        dir = env.options.outputDir <> "/" <> modName
        rel = modName <> "/index.php"
      Profile.measureEffect env.profile "php.write" modName do
        FileEmission.mkdirAndWriteIfChanged dir (dir <> "/index.php") code
        rememberOutput env.prepared.refs.outputs false rel code
    Nothing -> pure unit
  pure { state, isFresh }
