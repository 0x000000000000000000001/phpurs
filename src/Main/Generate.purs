-- | Restore cached modules or optimize, translate and publish fresh PHP modules.
module Main.Generate (generate) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldM, for_)
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, runAff_, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error, message, throwException)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Main.Generate.PostPbo (generateSequentialPostPbo)
import Main.Generate.PostPbo.Parallel (generateParallelPostPbo)
import Main.GenerateNative as GenerateNative
import Main.Options (Options)
import Main.Prepare (Prepared)
import Phpurs.Build.FileEmission as FileEmission
import Phpurs.Build.Metrics as Metrics
import Phpurs.Build.ModuleState
  ( ModuleState
  , TranslatedModule
  , printModuleState
  , publishModuleStateWithProfile
  , supportsEmission
  , translateDevModuleState
  , translateModuleStateWithContracts
  )
import Phpurs.Build.OutputManifest (rememberOutput)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.Profile as Profile
import Phpurs.Build.PurmetaBudget as PurmetaBudget
import Phpurs.Build.PurmetaProfile (withProfile)
import Phpurs.Build.WarmState (WarmBackendState)
import Phpurs.PhpAst.Metrics (countModuleNodes)
import PureScript.Backend.Optimizer.Builder
  ( BuildEnv
  , BuildOptions
  , JobScheduler
  , buildModulesParallelWithBindingLookupAndProfile
  , buildModulesWithObservationAndProfile
  )
import PureScript.Backend.Optimizer.Convert (BackendModule, OptimizationSteps)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName, importName)
import PureScript.Backend.Optimizer.Semantics (OptimizationProfile(..))
import PureScript.Backend.Optimizer.Semantics.Foreign (coreForeignSemantics)

type Context =
  { profile :: Profile.Profile
  , options :: Options
  , prepared :: Prepared
  }

type SyncHooks =
  { load :: ModuleName -> Effect (Maybe ModuleState)
  , store :: ModuleState -> Effect Unit
  }

data PendingEntry
  = PendingRestored ModuleState
  | PendingFresh (Parallel.Future TranslatedModule)

data ReadyEntry
  = ReadyRestored ModuleState
  | ReadyFresh TranslatedModule

makeBuildOptions
  :: Context
  -> (BuildEnv -> Module Ann -> Aff (Maybe BackendModule))
  -> (BuildEnv -> Module Ann -> BackendModule -> OptimizationSteps -> Aff Unit)
  -> BuildOptions Aff
makeBuildOptions { options, prepared } onSkipModule onCodegenModule =
  { directives: prepared.directives
  , rewriteLimit: options.rewriteLimit
  , analyzeCustom: \_ _ -> Nothing
  , foreignSemantics: coreForeignSemantics
  , traceIdents: Set.empty
  , onPrepareModule: \_ m -> pure m
  , onSkipModule
  , onCodegenModule
  }

logVerboseCodegen :: Context -> BackendModule -> Effect Unit
logVerboseCodegen { profile, options } backendMod =
  when options.verbose do
    let modNameStr = unwrap backendMod.name
    Profile.measureEffect profile "diagnostics" modNameStr do
      let totalNodes = countModuleNodes backendMod
      Console.log $ "Generating PHP code for " <> modNameStr
        <> " (Total AST Nodes: "
        <> show totalNodes
        <> ")"

restoreModule :: Context -> ModuleName -> Aff (Maybe BackendModule)
restoreModule { profile, options, prepared } moduleName = do
  let name = unwrap moduleName
  restored <- Profile.measureAff profile "cache.load" name \_ -> prepared.cache.hooks.load
    moduleName
  case restored of
    Just state
      | state.backend.name == moduleName && supportsEmission options.emission state -> do
          liftEffect $ Profile.restoredModule profile name
          publishModuleStateWithProfile profile options.emission options.outputDir prepared.refs
            state
          pure (Just state.backend)
    _ -> do
      liftEffect $ Profile.beginOptimization profile name
      pure Nothing

translateBackend
  :: Context -> Module Ann -> Map String Int -> BackendModule -> Effect TranslatedModule
translateBackend { profile, options, prepared } (Module coreFnMod) currentArities backendMod = do
  let
    modNameStr = unwrap backendMod.name
    importsArray = map (\i -> String.split (Pattern ".") (unwrap (importName i)))
      coreFnMod.imports
    foreignSource = fromMaybe "" (Map.lookup backendMod.name prepared.foreignSources)
  Profile.measurePure profile "translate" modNameStr \_ ->
    if options.devMode then
      translateDevModuleState importsArray foreignSource currentArities backendMod
    else
      translateModuleStateWithContracts prepared.nativeCallbacks prepared.traversals importsArray
        foreignSource
        currentArities
        backendMod

emitModule :: Context -> Module Ann -> BackendModule -> Aff Unit
emitModule context@{ profile, options, prepared } coreFnMod backendMod = do
  liftEffect $ Profile.endOptimization profile
  let modNameStr = unwrap backendMod.name
  liftEffect $ logVerboseCodegen context backendMod
  currentArities <- liftEffect $ Ref.read prepared.refs.globalAritiesRef
  translated <- liftEffect $ translateBackend context coreFnMod currentArities backendMod
  when (not (Array.null translated.foreignErrors)) $
    throwError (error (String.joinWith "\n" translated.foreignErrors))
  state <- liftEffect $ Profile.measurePure profile "print" modNameStr \_ ->
    printModuleState options.emission translated
  publishModuleStateWithProfile profile options.emission options.outputDir prepared.refs state
  Profile.measureAff profile "cache.store" modNameStr \_ -> prepared.cache.hooks.store state

preloadRestored
  :: Context
  -> SyncHooks
  -> List (Module Ann)
  -> Effect { headers :: Map String BackendModule, states :: Map ModuleName ModuleState }
preloadRestored { profile, options } syncHooks modules =
  foldM step { headers: Map.empty, states: Map.empty } modules
  where
  step acc (Module m) = do
    let name = unwrap m.name
    mbState <- Profile.measureEffect profile "cache.load" name (syncHooks.load m.name)
    case mbState of
      Just st | st.backend.name == m.name && supportsEmission options.emission st -> do
        Profile.restoredModule profile name
        pure
          { headers: Map.insert name st.backend acc.headers
          , states: Map.insert m.name st acc.states
          }
      _ -> pure acc

resolveCanonical
  :: Array PendingEntry
  -> Effect { entries :: Array ReadyEntry, arities :: Map String Int, errors :: Array String }
resolveCanonical pending = do
  init <- foldM step { rev: Nil, arities: Map.empty, errors: [] } pending
  pure
    { entries: Array.reverse (Array.fromFoldable init.rev)
    , arities: init.arities
    , errors: init.errors
    }
  where
  step acc entry
    | not (Array.null acc.errors) = pure acc
    | otherwise = case entry of
        PendingRestored st -> pure
          { rev: Cons (ReadyRestored st) acc.rev
          , arities: Map.union st.arities acc.arities
          , errors: []
          }
        PendingFresh fut -> do
          tr <- Parallel.awaitFuture fut
          if not (Array.null tr.foreignErrors) then
            pure (acc { errors = tr.foreignErrors })
          else
            let
              allArities = Map.union tr.arities acc.arities
            in
              pure
                { rev: Cons (ReadyFresh (tr { allArities = allArities })) acc.rev
                , arities: allArities
                , errors: []
                }

emitOneParallel :: Context -> ReadyEntry -> Effect { state :: ModuleState, isFresh :: Boolean }
emitOneParallel { profile, options, prepared } entry = do
  Tuple state isFresh <- case entry of
    ReadyRestored st -> pure (Tuple st false)
    ReadyFresh tr -> do
      let modName = unwrap tr.backend.name
      st <- Profile.measurePure profile "print" modName \_ ->
        printModuleState options.emission tr
      pure (Tuple st true)
  unless (supportsEmission options.emission state) $
    throwException (error "Incomplete PHP module state")
  let modName = unwrap state.backend.name
  when options.emission.emitModules case state.modularPhp of
    Just code -> do
      Ref.modify_ (Map.insert state.backend.name code) prepared.refs.modularCodeRef
      let
        dir = options.outputDir <> "/" <> modName
        rel = modName <> "/index.php"
      Profile.measureEffect profile "php.write" modName do
        FileEmission.mkdirAndWriteIfChanged dir (dir <> "/index.php") code
        rememberOutput prepared.refs.outputs false rel code
    Nothing -> pure unit
  pure { state, isFresh }

finalizeParallel
  :: Context
  -> SyncHooks
  -> Map String Int
  -> Array { state :: ModuleState, isFresh :: Boolean }
  -> Effect Unit
finalizeParallel { profile, options, prepared } syncHooks finalArities emitted = do
  Ref.write finalArities prepared.refs.globalAritiesRef
  when options.emission.emitBundle do
    let
      bundleMods = Array.mapMaybe
        (\item -> map (\code -> { name: item.state.backend.name, code }) item.state.bundlePhp)
        emitted
      joined = String.joinWith "\n" (map _.code bundleMods)
    when (not (Array.null bundleMods)) do
      Ref.modify_ (\prev -> prev <> joined <> "\n") prepared.refs.bundleContentRef
      Ref.modify_ (\prev -> prev <> bundleMods) prepared.refs.bundleModulesRef
  for_ emitted \item -> when item.isFresh do
    Profile.measureEffect profile "cache.store" (unwrap item.state.backend.name)
      (syncHooks.store item.state)

makeParallelScheduler
  :: Context
  -> Parallel.JobPool
  -> Parallel.JobPool
  -> Parallel.FutureMap TranslatedModule
  -> JobScheduler Aff
makeParallelScheduler context@{ profile } pboPool trPool trMap =
  { fork: \task -> liftEffect $ Parallel.forkRaw pboPool $ runAff_
      ( case _ of
          Left err -> Parallel.failJob pboPool (message err)
          Right job -> do
            when (Profile.enabled profile && not job.cached) $
              Profile.recordOptimization profile (unwrap job.backendMod.name) job.attemptMillis
            when (not job.cached && Set.isEmpty job.pendingDeps) do
              fut <- Parallel.spawnFuture trPool \_ ->
                translateBackend context job.coreFnModule Map.empty job.backendMod
              Parallel.putFuture trMap job.index fut
            Parallel.completeJob pboPool job
      )
      (task unit)
  , await: liftEffect $ Parallel.awaitJob pboPool
  }

generateParallel :: Int -> SyncHooks -> Context -> List (Module Ann) -> Aff Unit
generateParallel jobs syncHooks context@{ options } modules = do
  let optProfile = if options.devMode then Dev else Release
  preloaded <- liftEffect $ preloadRestored context syncHooks modules
  pboPool <- liftEffect $ Parallel.newJobPool jobs
  trPool <- liftEffect $ Parallel.newJobPool jobs
  trMap <- liftEffect Parallel.newFutureMap
  pendingRef <- liftEffect $ Ref.new Nil
  let
    scheduler = makeParallelScheduler context pboPool trPool trMap
    onReuse _ _ backendMod = liftEffect case Map.lookup backendMod.name preloaded.states of
      Just st -> Ref.modify_ (Cons (PendingRestored st)) pendingRef
      Nothing -> pure unit
    onCodegen buildEnv coreFnMod backendMod _ = liftEffect do
      logVerboseCodegen context backendMod
      fut <- Parallel.takeOrSpawnFuture trPool trMap buildEnv.moduleIndex \_ ->
        translateBackend context coreFnMod Map.empty backendMod
      Ref.modify_ (Cons (PendingFresh fut)) pendingRef
  buildModulesParallelWithBindingLookupAndProfile
    optProfile
    Nothing
    preloaded.headers
    Map.empty
    pure
    Nothing
    Nothing
    onReuse
    { jobs, scheduler, onStats: Nothing }
    (makeBuildOptions context (\_ _ -> pure Nothing) onCodegen)
    modules
  emittedResult <- liftEffect do
    pending <- Array.reverse <<< Array.fromFoldable <$> Ref.read pendingRef
    resolved <- resolveCanonical pending
    if not (Array.null resolved.errors) then
      pure (Just (String.joinWith "\n" resolved.errors))
    else do
      emitted <- Parallel.parMapEffect jobs (emitOneParallel context) resolved.entries
      finalizeParallel context syncHooks resolved.arities emitted
      pure Nothing
  case emittedResult of
    Just errMsg -> throwError (error errMsg)
    Nothing -> pure unit

generateSequential :: Context -> List (Module Ann) -> Aff Unit
generateSequential context@{ options } modules = do
  let optProfile = if options.devMode then Dev else Release
  buildModulesWithObservationAndProfile
    optProfile
    Nothing
    (\_ _ _ -> pure unit)
    ( makeBuildOptions
        context
        (\_ (Module m) -> restoreModule context m.name)
        (\_ core backend _ -> emitModule context core backend)
    )
    modules

generate
  :: Maybe (Ref WarmBackendState)
  -> Profile.Profile
  -> Options
  -> Prepared
  -> (Module Ann -> Aff (Module Ann))
  -> List (Module Ann)
  -> Aff Unit
generate mbWarmBackend profile options prepared prepareFresh modules = do
  let context = { profile, options, prepared }
  jobs <- liftEffect Parallel.defaultJobs
  Metrics.measureDetailed options.quiet (options.verbose || options.profileBuild) "optimize + emit"
    \_ ->
      PurmetaBudget.withBudget options.purmetaBudget
        $ withProfile options.profilePurmeta
        $ case prepared.nativeCache of
            Just nativeSession ->
              GenerateNative.generateNative
                (max 1 jobs)
                mbWarmBackend
                nativeSession
                { profile
                , options
                , prepared
                , prepareFresh
                , translateBackend: translateBackend context
                , logVerboseCodegen: logVerboseCodegen context
                , makeBuildOptions: makeBuildOptions context
                }
                modules
            Nothing ->
              let
                postPboEnv =
                  { profile
                  , options
                  , prepared
                  , translateBackend: translateBackend context
                  , logVerboseCodegen: logVerboseCodegen context
                  , makeBuildOptions: makeBuildOptions context
                  , finalizeParallel: finalizeParallel context
                  }
              in
                case jobs > 1, prepared.cache.sync of
                  true, Just syncHooks ->
                    if prepared.usePostPboDemand then
                      generateParallelPostPbo jobs syncHooks postPboEnv modules
                    else
                      generateParallel jobs syncHooks context modules
                  _, _ ->
                    if prepared.usePostPboDemand then
                      generateSequentialPostPbo postPboEnv modules
                    else
                      generateSequential context modules
