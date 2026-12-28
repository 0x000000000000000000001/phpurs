-- | Parallel build driver backed by the observation-driven native disk cache.
module Main.GenerateNative
  ( NativeCallbacks
  , generateNative
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldM, for_)
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, attempt, runAff_, throwError)
import Effect.Class (liftEffect)
import Effect.Exception (error, message, throwException)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Main.Options (Options)
import Main.Prepare (Prepared)
import Phpurs.Build.CacheBin as Bin
import Phpurs.Build.CacheWire (EncodedImpls, encodeAndHashImpls)
import Phpurs.Build.FileEmission as FileEmission
import Phpurs.Build.ModuleState (ModuleState, TranslatedModule, printModuleState, supportsEmission)
import Phpurs.Build.NativeCache as NativeCache
import Phpurs.Build.OutputManifest (rememberOutputHash)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.Profile as Profile
import Phpurs.Build.WarmState (WarmBackendState, recordNativeWarmState)
import PureScript.Backend.Optimizer.Builder
  ( BuildEnv
  , BuildOptions
  , JobScheduler
  , buildModulesParallelWithBindingLookupAndProfile
  )
import PureScript.Backend.Optimizer.Convert (BackendModule, OptimizationSteps)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName(..))
import PureScript.Backend.Optimizer.Observation as Observation
import PureScript.Backend.Optimizer.Semantics (OptimizationProfile(..))

type NativeCallbacks =
  { profile :: Profile.Profile
  , options :: Options
  , prepared :: Prepared
  , prepareFresh :: Module Ann -> Aff (Module Ann)
  , translateBackend :: Module Ann -> Map String Int -> BackendModule -> Effect TranslatedModule
  , logVerboseCodegen :: BackendModule -> Effect Unit
  , makeBuildOptions ::
      (BuildEnv -> Module Ann -> Aff (Maybe BackendModule))
      -> (BuildEnv -> Module Ann -> BackendModule -> OptimizationSteps -> Aff Unit)
      -> BuildOptions Aff
  }

type FreshTranslation =
  { tr :: TranslatedModule
  , encodedImpls :: Maybe EncodedImpls
  }

data PendingNative
  = PendingRestored NativeCache.LoadedEntry
  | PendingFresh (Parallel.Future FreshTranslation)

data ReadyNative
  = ReadyRestored NativeCache.LoadedEntry
  | ReadyFresh FreshTranslation

type EmittedNative =
  { name :: String
  , bundlePhp :: Maybe String
  , fresh ::
      Maybe
        { tr :: TranslatedModule
        , state :: ModuleState
        , modularSha :: String
        , encodedImpls :: Maybe EncodedImpls
        }
  }

generateNative
  :: Int
  -> Maybe (Ref WarmBackendState)
  -> NativeCache.NativeSession
  -> NativeCallbacks
  -> List (Module Ann)
  -> Aff Unit
generateNative jobs mbWarm session cb modules =
  go (Array.length session.orderedNames + 1) true
  where
  go retriesLeft useWarm = do
    res <- attempt (runNativeAttempt jobs (if useWarm then mbWarm else Nothing) session cb modules)
    case res of
      Right _ -> pure unit
      Left err
        | retriesLeft > 0
            && String.contains (Pattern NativeCache.cacheCorruptMarker) (message err) -> do
            liftEffect $ for_ mbWarm \r ->
              Ref.modify_ (_ { metas = Map.empty, impls = Map.empty }) r
            go (retriesLeft - 1) false
        | otherwise -> throwError err

runNativeAttempt
  :: Int
  -> Maybe (Ref WarmBackendState)
  -> NativeCache.NativeSession
  -> NativeCallbacks
  -> List (Module Ann)
  -> Aff Unit
runNativeAttempt jobs mbWarm session cb modules = do
  let optProfile = if cb.options.devMode then Dev else Release
  preloaded <- liftEffect $ Profile.measureEffect cb.profile "cache.load" "" do
    { metas, impls } <- case mbWarm of
      Nothing -> pure { metas: Map.empty, impls: Map.empty }
      Just r -> do
        wb <- Ref.read r
        pure { metas: wb.metas, impls: wb.impls }
    NativeCache.preloadBuildWithWarm jobs metas impls session
  let
    hasCandidates = not (Map.isEmpty preloaded.candidates)
    dirtyCount = Array.length session.orderedNames - Set.size preloaded.provenHits
    poolJobs = max 1 (min jobs dirtyCount)
  pboPool <- liftEffect $ Parallel.newJobPool poolJobs
  trPool <- liftEffect $ Parallel.newJobPool poolJobs
  trMap <- liftEffect Parallel.newFutureMap
  pendingRef <- liftEffect $ Ref.new Nil
  readsRef <- liftEffect $ Ref.new (Map.empty :: Map String Observation.Reads)
  let
    scheduler = makeNativeScheduler cb preloaded hasCandidates pboPool trPool trMap
    observer =
      { onSkipModule: \buildEnv (Module m) view ->
          liftEffect $ NativeCache.validateCandidate session preloaded buildEnv.moduleIndex m.name
            view
      , onReads: \_ (Module m) reads ->
          liftEffect $ Ref.modify_ (Map.insert (unwrap m.name) reads) readsRef
      }
    onReuse _ _ backendMod = liftEffect do
      let name = unwrap backendMod.name
      Profile.restoredModule cb.profile name
      case Map.lookup name preloaded.loaded of
        Just entry -> Ref.modify_ (Cons (PendingRestored entry)) pendingRef
        Nothing -> throwException (error ("Missing native cache entry for " <> name))
    onCodegen buildEnv coreFnMod backendMod _ = liftEffect do
      cb.logVerboseCodegen backendMod
      fut <- Parallel.takeOrSpawnFuture trPool trMap buildEnv.moduleIndex \_ -> do
        tr <- cb.translateBackend coreFnMod Map.empty backendMod
        pure { tr, encodedImpls: Nothing }
      Ref.modify_ (Cons (PendingFresh fut)) pendingRef
  buildModulesParallelWithBindingLookupAndProfile
    optProfile
    Nothing
    preloaded.restoredHeaders
    preloaded.schedulingHints
    cb.prepareFresh
    (Just (NativeCache.loadCachedImpls session preloaded))
    (Just observer)
    onReuse
    { jobs: poolJobs, scheduler, onStats: Nothing }
    (cb.makeBuildOptions (\_ _ -> pure Nothing) onCodegen)
    modules
  finishNativeAttempt jobs mbWarm session preloaded hasCandidates cb pendingRef readsRef

finishNativeAttempt
  :: Int
  -> Maybe (Ref WarmBackendState)
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> Boolean
  -> NativeCallbacks
  -> Ref (List PendingNative)
  -> Ref (Map String Observation.Reads)
  -> Aff Unit
finishNativeAttempt jobs mbWarm session preloaded hasCandidates cb pendingRef readsRef = do
  emittedResult <- liftEffect do
    pending <- Array.reverse <<< Array.fromFoldable <$> Ref.read pendingRef
    resolved <- resolveNativeCanonical pending
    if not (Array.null resolved.errors) then
      pure (Just (String.joinWith "\n" resolved.errors))
    else do
      emitted <- emitEntries jobs session preloaded cb resolved.entries
      readsMap <- Ref.read readsRef
      saved <- finalizeNative jobs session preloaded hasCandidates cb readsMap resolved.arities
        emitted
      newImpls <- Ref.read preloaded.decodedImpls
      let
        loadedMetas = map (\e -> Tuple e.selfKey e.meta)
          (Array.fromFoldable (Map.values preloaded.loaded))
      recordNativeWarmState mbWarm loadedMetas saved newImpls
      pure Nothing
  case emittedResult of
    Just errMsg -> throwError (error errMsg)
    Nothing -> pure unit

emitEntries
  :: Int
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> NativeCallbacks
  -> Array ReadyNative
  -> Effect (Array EmittedNative)
emitEntries jobs session preloaded cb entries =
  let
    needsWork = case _ of
      ReadyFresh _ -> true
      ReadyRestored entry ->
        not (cb.options.emission.emitModules && not cb.options.emission.emitBundle && entry.diskOk)
    workCount = Array.length (Array.filter needsWork entries)
  in
    if workCount < 4 then traverse (emitOneNative session preloaded cb) entries
    else Parallel.parMapEffect (min jobs workCount) (emitOneNative session preloaded cb) entries

makeNativeScheduler
  :: NativeCallbacks
  -> NativeCache.PreloadedBuild
  -> Boolean
  -> Parallel.JobPool
  -> Parallel.JobPool
  -> Parallel.FutureMap FreshTranslation
  -> JobScheduler Aff
makeNativeScheduler cb preloaded hasCandidates pboPool trPool trMap =
  { fork: \task -> liftEffect $ Parallel.forkRaw pboPool $ runAff_
      ( case _ of
          Left err -> Parallel.failJob pboPool (message err)
          Right job -> do
            when (Profile.enabled cb.profile && not job.cached) $
              Profile.recordOptimization cb.profile (unwrap job.backendMod.name) job.attemptMillis
            when (not job.cached && Set.isEmpty job.pendingDeps) do
              if hasCandidates then do
                let name = unwrap job.backendMod.name
                enc <- encodeAndHashImpls job.backendMod.implementations
                NativeCache.publishOwnerImplHashes preloaded.live name enc.hashes
                tr <- cb.translateBackend job.coreFnModule Map.empty job.backendMod
                NativeCache.publishOwnerArities preloaded.live name tr.arities
                fut <- Parallel.resolvedFuture { tr, encodedImpls: Just enc }
                Parallel.putFuture trMap job.index fut
              else do
                fut <- Parallel.spawnFuture trPool \_ -> do
                  tr <- cb.translateBackend job.coreFnModule Map.empty job.backendMod
                  pure { tr, encodedImpls: Nothing }
                Parallel.putFuture trMap job.index fut
            Parallel.completeJob pboPool job
      )
      (task unit)
  , await: liftEffect $ Parallel.awaitJob pboPool
  }

resolveNativeCanonical
  :: Array PendingNative
  -> Effect { entries :: Array ReadyNative, arities :: Map String Int, errors :: Array String }
resolveNativeCanonical pending = do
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
        PendingRestored loaded -> pure
          { rev: Cons (ReadyRestored loaded) acc.rev
          , arities: Map.union loaded.meta.arities acc.arities
          , errors: []
          }
        PendingFresh fut -> do
          fresh <- Parallel.awaitFuture fut
          let tr = fresh.tr
          if not (Array.null tr.foreignErrors) then
            pure (acc { errors = tr.foreignErrors })
          else
            let
              allArities = Map.union tr.arities acc.arities
            in
              pure
                { rev: Cons (ReadyFresh (fresh { tr = tr { allArities = allArities } })) acc.rev
                , arities: allArities
                , errors: []
                }

emitOneNative
  :: NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> NativeCallbacks
  -> ReadyNative
  -> Effect EmittedNative
emitOneNative session preloaded cb = case _ of
  ReadyRestored entry ->
    if cb.options.emission.emitModules && not cb.options.emission.emitBundle && entry.diskOk then do
      rememberOutputHash cb.prepared.refs.outputs false (entry.name <> "/index.php")
        entry.meta.modularSha
      pure { name: entry.name, bundlePhp: Nothing, fresh: Nothing }
    else do
      php <- NativeCache.loadCachedPhpOrFail session entry
      when cb.options.emission.emitModules case php.modularPhp of
        Just code -> writeModular session preloaded cb entry.name code entry.meta.modularSha
        Nothing -> throwException (error "Incomplete PHP module state")
      when (cb.options.emission.emitBundle && php.bundlePhp == Nothing) $
        throwException (error "Incomplete PHP module state")
      pure { name: entry.name, bundlePhp: php.bundlePhp, fresh: Nothing }
  ReadyFresh { tr, encodedImpls } -> do
    let name = unwrap tr.backend.name
    st <- Profile.measurePure cb.profile "print" name \_ ->
      printModuleState cb.options.emission tr
    unless (supportsEmission cb.options.emission st) $
      throwException (error "Incomplete PHP module state")
    let
      modularSha = case st.modularPhp of
        Just code -> Bin.sha256Utf8 code
        Nothing -> ""
    when cb.options.emission.emitModules case st.modularPhp of
      Just code -> writeModular session preloaded cb name code modularSha
      Nothing -> pure unit
    pure { name, bundlePhp: st.bundlePhp, fresh: Just { tr, state: st, modularSha, encodedImpls } }

writeModular
  :: NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> NativeCallbacks
  -> String
  -> String
  -> String
  -> Effect Unit
writeModular session preloaded cb name code modularSha = do
  let
    dir = cb.options.outputDir <> "/" <> name
    rel = name <> "/index.php"
    sha = if modularSha /= "" then modularSha else Bin.sha256Utf8 code
  Ref.modify_ (Map.insert (ModuleName name) code) cb.prepared.refs.modularCodeRef
  Profile.measureEffect cb.profile "php.write" name do
    FileEmission.mkdirAndWriteIfChanged dir (dir <> "/index.php") code
    rememberOutputHash cb.prepared.refs.outputs false rel sha
    NativeCache.recordDiskStat session preloaded rel sha

finalizeNative
  :: Int
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> Boolean
  -> NativeCallbacks
  -> Map String Observation.Reads
  -> Map String Int
  -> Array EmittedNative
  -> Effect (Array NativeCache.SavedModule)
finalizeNative jobs session preloaded hasCandidates cb readsMap finalArities emitted = do
  Ref.write finalArities cb.prepared.refs.globalAritiesRef
  when cb.options.emission.emitBundle do
    let
      bundleMods = Array.mapMaybe
        (\item -> map (\code -> { name: ModuleName item.name, code }) item.bundlePhp)
        emitted
      joined = String.joinWith "\n" (map _.code bundleMods)
    when (not (Array.null bundleMods)) do
      Ref.modify_ (\prev -> prev <> joined <> "\n") cb.prepared.refs.bundleContentRef
      Ref.modify_ (\prev -> prev <> bundleMods) cb.prepared.refs.bundleModulesRef
  let
    freshInputs = Array.mapMaybe
      ( \item -> map
          ( \f ->
              { name: item.name
              , tr: f.tr
              , state: f.state
              , modularSha: f.modularSha
              , encodedImpls: f.encodedImpls
              , reads: Map.lookup item.name readsMap
              }
          )
          item.fresh
      )
      emitted
    misses = Array.length freshInputs
    hits = Array.length emitted - misses
  savedRes <- Profile.measureEffect cb.profile "cache.store" "" do
    res <-
      if Array.null freshInputs then pure { count: 0, saved: [] }
      else NativeCache.storeFreshModules jobs session preloaded hasCandidates freshInputs
    NativeCache.flushCacheIndex session preloaded
    pure res
  session.recordSummary { hits, misses, stores: savedRes.count }
  pure savedRes.saved
