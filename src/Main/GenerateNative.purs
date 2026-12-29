-- | Parallel build driver backed by the observation-driven native disk cache.
module Main.GenerateNative
  ( module EmitExport
  , generateNative
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (for_)
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Effect.Aff (Aff, attempt, runAff_, throwError)
import Effect.Class (liftEffect)
import Effect.Exception (error, message, throwException)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Main.GenerateNative.Emit (NativeCallbacks) as EmitExport
import Main.GenerateNative.Emit
  ( FreshTranslation
  , NativeCallbacks
  , PendingNative(..)
  , emitEntries
  , finalizeNative
  , resolveNativeCanonical
  )
import Main.GenerateNative.PostPbo (runNativePostPboAttempt)
import Phpurs.Build.CacheWire (encodeAndHashImpls)
import Phpurs.Build.NativeCache as NativeCache
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.Profile as Profile
import Phpurs.Build.WarmState (WarmBackendState, recordNativeWarmState)
import PureScript.Backend.Optimizer.Builder
  ( JobScheduler
  , buildModulesParallelWithBindingLookupAndProfile
  )
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..))
import PureScript.Backend.Optimizer.Observation as Observation
import PureScript.Backend.Optimizer.Semantics (OptimizationProfile(..))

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
  preloaded <- liftEffect $ Profile.measureEffect cb.profile "cache.load" "" do
    { metas, impls } <- case mbWarm of
      Nothing -> pure { metas: Map.empty, impls: Map.empty }
      Just r -> do
        wb <- Ref.read r
        pure { metas: wb.metas, impls: wb.impls }
    NativeCache.preloadBuildWithWarm jobs metas impls session
  if cb.prepared.usePostPboDemand then
    runNativePostPboAttempt jobs mbWarm session preloaded cb modules
  else
    runNativeSingleStage jobs mbWarm session preloaded cb modules

runNativeSingleStage
  :: Int
  -> Maybe (Ref WarmBackendState)
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> NativeCallbacks
  -> List (Module Ann)
  -> Aff Unit
runNativeSingleStage jobs mbWarm session preloaded cb modules = do
  let
    optProfile = if cb.options.devMode then Dev else Release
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
        pure { tr, encodedImpls: Nothing, postPboMeta: Nothing }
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
                fut <- Parallel.resolvedFuture { tr, encodedImpls: Just enc, postPboMeta: Nothing }
                Parallel.putFuture trMap job.index fut
              else do
                fut <- Parallel.spawnFuture trPool \_ -> do
                  tr <- cb.translateBackend job.coreFnModule Map.empty job.backendMod
                  pure { tr, encodedImpls: Nothing, postPboMeta: Nothing }
                Parallel.putFuture trMap job.index fut
            Parallel.completeJob pboPool job
      )
      (task unit)
  , await: liftEffect $ Parallel.awaitJob pboPool
  }
