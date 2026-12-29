-- | 3-stage Release Post-PBO `Purlog.Demand` pipeline with incremental cache
-- | wake-up soundness for the native observation-driven disk cache.
module Main.GenerateNative.PostPbo (runNativePostPboAttempt) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl, for_)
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
import Effect.Console as Console
import Effect.Exception (error, message, throwException)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Main.GenerateNative.Emit
  ( FreshTranslation
  , NativeCallbacks
  , PendingNative(..)
  , emitEntries
  , finalizeNative
  , resolveNativeCanonical
  )
import Phpurs.Analysis.PurlogDemand
  ( cachedPostPboStateFor
  , computePhpPostPboDemand
  , formatPostPboDemandStats
  , pruneBackendModule
  )
import Phpurs.Build.CacheWire (EncodedImpls, emptyHeaderModule, encodeAndHashImpls)
import Phpurs.Build.NativeCache as NativeCache
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.PostPbo as PostPbo
import Phpurs.Build.Profile as Profile
import Phpurs.Build.WarmState (WarmBackendState, recordNativeWarmState)
import PureScript.Backend.Optimizer.Builder
  ( JobScheduler
  , ParallelJob
  , buildModulesParallelWithBindingLookupAndProfile
  )
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName(..))
import PureScript.Backend.Optimizer.Observation as Observation
import PureScript.Backend.Optimizer.Semantics (OptimizationProfile(..))
import Purlog.Demand (DeclRef, DemandResult)

type FreshOptNative =
  { coreFnMod :: Module Ann
  , backendMod :: BackendModule
  , encodedImpls :: Maybe EncodedImpls
  }

data Stage1Native
  = Stage1Restored NativeCache.LoadedEntry
  | Stage1Fresh FreshOptNative

type Stage2Result =
  { freshMap :: Map String FreshOptNative
  , freshRefs :: Map String (Map String (Array DeclRef))
  , restoredMap :: Map String NativeCache.LoadedEntry
  , postPboDemand :: DemandResult
  }

runNativePostPboAttempt
  :: Int
  -> Maybe (Ref WarmBackendState)
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> NativeCallbacks
  -> List (Module Ann)
  -> Aff Unit
runNativePostPboAttempt jobs mbWarm session preloaded cb modules = do
  let
    hasCandidates = not (Map.isEmpty preloaded.candidates)
    dirtyCount = Array.length session.orderedNames - Set.size preloaded.provenHits
    poolJobs = max 1 (min jobs dirtyCount)
  stage1 <- runStage1 poolJobs session preloaded hasCandidates cb modules
  stage2 <- runStage2 jobs session preloaded cb modules stage1.entries stage1.readsRef
  when (stage2.postPboDemand.enabled && (cb.options.verbose || cb.options.profileBuild))
    $ liftEffect
    $ Console.error (formatPostPboDemandStats stage2.postPboDemand)
  liftEffect $ for_ (Array.fromFoldable (Map.values stage2.restoredMap)) \entry ->
    Profile.restoredModule cb.profile entry.name
  runStage3 jobs mbWarm session preloaded hasCandidates cb stage1.entries stage1.readsRef stage2

runStage1
  :: Int
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> Boolean
  -> NativeCallbacks
  -> List (Module Ann)
  -> Aff { entries :: Array Stage1Native, readsRef :: Ref (Map String Observation.Reads) }
runStage1 poolJobs session preloaded hasCandidates cb modules = do
  pboPool <- liftEffect $ Parallel.newJobPool poolJobs
  encMap <- liftEffect Parallel.newFutureMap
  stage1Ref <- liftEffect $ Ref.new Nil
  readsRef <- liftEffect $ Ref.new (Map.empty :: Map String Observation.Reads)
  let
    scheduler = makeNativePboScheduler cb pboPool \job ->
      when (hasCandidates && Set.isEmpty job.pendingDeps) do
        let name = unwrap job.backendMod.name
        enc <- encodeAndHashImpls job.backendMod.implementations
        NativeCache.publishOwnerImplHashes preloaded.live name enc.hashes
        fut <- Parallel.resolvedFuture (Just enc)
        Parallel.putFuture encMap job.index fut
    observer =
      { onSkipModule: \buildEnv (Module m) view ->
          liftEffect $ NativeCache.validateCandidate session preloaded buildEnv.moduleIndex m.name
            view
      , onReads: \_ (Module m) reads ->
          liftEffect $ Ref.modify_ (Map.insert (unwrap m.name) reads) readsRef
      }
    onReuse _ _ backendMod = liftEffect do
      let name = unwrap backendMod.name
      case Map.lookup name preloaded.loaded of
        Just entry -> Ref.modify_ (Cons (Stage1Restored entry)) stage1Ref
        Nothing -> throwException (error ("Missing native cache entry for " <> name))
    onCodegen buildEnv coreFnMod backendMod _ = liftEffect do
      enc <-
        if hasCandidates then do
          fut <- Parallel.takeOrSpawnFuture pboPool encMap buildEnv.moduleIndex \_ -> pure Nothing
          Parallel.awaitFuture fut
        else pure Nothing
      Ref.modify_ (Cons (Stage1Fresh { coreFnMod, backendMod, encodedImpls: enc })) stage1Ref
  buildModulesParallelWithBindingLookupAndProfile
    Release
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
  entries <- liftEffect $ Array.reverse <<< Array.fromFoldable <$> Ref.read stage1Ref
  pure { entries, readsRef }

makeNativePboScheduler
  :: NativeCallbacks
  -> Parallel.JobPool
  -> (ParallelJob -> Effect Unit)
  -> JobScheduler Aff
makeNativePboScheduler cb pool onFresh =
  { fork: \task -> liftEffect $ Parallel.forkRaw pool $ runAff_
      ( case _ of
          Left err -> Parallel.failJob pool (message err)
          Right job -> do
            when (Profile.enabled cb.profile && not job.cached) $
              Profile.recordOptimization cb.profile (unwrap job.backendMod.name) job.attemptMillis
            when (not job.cached) (onFresh job)
            Parallel.completeJob pool job
      )
      (task unit)
  , await: liftEffect $ Parallel.awaitJob pool
  }

runStage2
  :: Int
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> NativeCallbacks
  -> List (Module Ann)
  -> Array Stage1Native
  -> Ref (Map String Observation.Reads)
  -> Aff Stage2Result
runStage2 jobs session preloaded cb modules entries readsRef = do
  let
    { freshMap: freshMap0, restoredMap: restoredMap0 } = partitionStage1 entries
    freshPairs0 = map (\(Tuple n opt) -> Tuple n opt.backendMod)
      (Map.toUnfoldable freshMap0 :: Array _)
  freshRefs0 <- liftEffect $ PostPbo.extractFreshDeclRefs jobs freshPairs0
  let
    solved0 = PostPbo.solvePostPboAndWoken
      { mbMain: cb.options.args.mbMainModule
      , orderedNames: session.orderedNames
      , baseFacts: cb.prepared.demandFacts
      , foreignSources: cb.prepared.foreignSources
      , freshRefs: freshRefs0
      , restoredRefs: map (\e -> e.meta.postPboDeclRefs) restoredMap0
      , restoredStates: map (\e -> PostPbo.cachedStateOf e.meta) restoredMap0
      }
  if Array.null solved0.wokenNames then
    pure
      { freshMap: freshMap0
      , freshRefs: freshRefs0
      , restoredMap: restoredMap0
      , postPboDemand: solved0.demand
      }
  else
    runWakeup jobs session preloaded cb modules readsRef freshMap0 freshRefs0 restoredMap0
      solved0.wokenNames

partitionStage1
  :: Array Stage1Native
  -> { freshMap :: Map String FreshOptNative
     , restoredMap :: Map String NativeCache.LoadedEntry
     }
partitionStage1 = foldl step { freshMap: Map.empty, restoredMap: Map.empty }
  where
  step acc = case _ of
    Stage1Restored entry -> acc { restoredMap = Map.insert entry.name entry acc.restoredMap }
    Stage1Fresh opt -> acc { freshMap = Map.insert (unwrap opt.backendMod.name) opt acc.freshMap }

runWakeup
  :: Int
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> NativeCallbacks
  -> List (Module Ann)
  -> Ref (Map String Observation.Reads)
  -> Map String FreshOptNative
  -> Map String (Map String (Array DeclRef))
  -> Map String NativeCache.LoadedEntry
  -> Array String
  -> Aff Stage2Result
runWakeup jobs session preloaded cb modules readsRef freshMap0 freshRefs0 restoredMap0 wokenNames =
  do
    let
      wokenSet = Set.fromFoldable wokenNames
      restoredKept = Map.filterKeys (\k -> not (Set.member k wokenSet)) restoredMap0
      skipHeaders = buildWakeSkipHeaders preloaded freshMap0 restoredKept
      loadImplsWake owner = case Map.lookup owner freshMap0 of
        Just opt -> pure opt.backendMod.implementations
        Nothing -> NativeCache.loadCachedImpls session preloaded owner
      wakeJobs = max 1 (min jobs (Array.length wokenNames))
    wakePool <- liftEffect $ Parallel.newJobPool wakeJobs
    wokenOptRef <- liftEffect $ Ref.new (Map.empty :: Map String FreshOptNative)
    let
      wakeObserver =
        { onSkipModule: \_ (Module m) _ -> pure (Map.lookup (unwrap m.name) skipHeaders)
        , onReads: \_ (Module m) reads ->
            liftEffect $ Ref.modify_ (Map.insert (unwrap m.name) reads) readsRef
        }
      onWakeCodegen _ coreFnMod backendMod _ = liftEffect $
        Ref.modify_
          (Map.insert (unwrap backendMod.name) { coreFnMod, backendMod, encodedImpls: Nothing })
          wokenOptRef
    buildModulesParallelWithBindingLookupAndProfile
      Release
      Nothing
      skipHeaders
      Map.empty
      cb.prepareFresh
      (Just loadImplsWake)
      (Just wakeObserver)
      (\_ _ _ -> pure unit)
      { jobs: wakeJobs
      , scheduler: makeNativePboScheduler cb wakePool (\_ -> pure unit)
      , onStats: Nothing
      }
      ( cb.makeBuildOptions (\_ (Module m) -> pure (Map.lookup (unwrap m.name) skipHeaders))
          onWakeCodegen
      )
      modules
    wokenOpt <- liftEffect $ Ref.read wokenOptRef
    finalizeNativeWake jobs session cb freshMap0 freshRefs0 restoredKept wokenOpt

buildWakeSkipHeaders
  :: NativeCache.PreloadedBuild
  -> Map String FreshOptNative
  -> Map String NativeCache.LoadedEntry
  -> Map String BackendModule
buildWakeSkipHeaders preloaded freshMap0 restoredKept =
  Map.union
    (map _.backendMod freshMap0)
    ( map
        ( \e -> fromMaybe (emptyHeaderModule (ModuleName e.name) e.meta.directives)
            (Map.lookup e.name preloaded.restoredHeaders)
        )
        restoredKept
    )

finalizeNativeWake
  :: Int
  -> NativeCache.NativeSession
  -> NativeCallbacks
  -> Map String FreshOptNative
  -> Map String (Map String (Array DeclRef))
  -> Map String NativeCache.LoadedEntry
  -> Map String FreshOptNative
  -> Aff Stage2Result
finalizeNativeWake jobs session cb freshMap0 freshRefs0 restoredKept wokenOpt = do
  let
    wokenPairs = map (\(Tuple n opt) -> Tuple n opt.backendMod)
      (Map.toUnfoldable wokenOpt :: Array _)
  wokenRefs <- liftEffect $ PostPbo.extractFreshDeclRefs jobs wokenPairs
  let
    freshMap1 = Map.union wokenOpt freshMap0
    freshRefs1 = Map.union wokenRefs freshRefs0
    restoredRefs1 = map (\e -> e.meta.postPboDeclRefs) restoredKept
    postPboDemand1 = computePhpPostPboDemand cb.options.args.mbMainModule session.orderedNames
      cb.prepared.demandFacts
      cb.prepared.foreignSources
      (Map.union freshRefs1 restoredRefs1)
  pure
    { freshMap: freshMap1
    , freshRefs: freshRefs1
    , restoredMap: restoredKept
    , postPboDemand: postPboDemand1
    }

runStage3
  :: Int
  -> Maybe (Ref WarmBackendState)
  -> NativeCache.NativeSession
  -> NativeCache.PreloadedBuild
  -> Boolean
  -> NativeCallbacks
  -> Array Stage1Native
  -> Ref (Map String Observation.Reads)
  -> Stage2Result
  -> Aff Unit
runStage3 jobs mbWarm session preloaded hasCandidates cb entries readsRef st2 = do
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
    for_ prunedInOrder \item -> cb.logVerboseCodegen item.pruned.backendMod
    translatedPairs <-
      if Array.length prunedInOrder <= 1 then traverse (translatePruned cb st2) prunedInOrder
      else Parallel.parMapEffect (min jobs (Array.length prunedInOrder)) (translatePruned cb st2)
        prunedInOrder
    pending <- traverse (toPending (Map.fromFoldable translatedPairs) st2.restoredMap) orderedNames
    resolved <- resolveNativeCanonical pending
    if not (Array.null resolved.errors) then pure (Just (String.joinWith "\n" resolved.errors))
    else do
      emitted <- emitEntries jobs session preloaded cb resolved.entries
      readsMap <- Ref.read readsRef
      saved <- finalizeNative jobs session preloaded hasCandidates cb readsMap resolved.arities
        emitted
      newImpls <- Ref.read preloaded.decodedImpls
      let
        loadedMetas = map (\e -> Tuple e.selfKey e.meta)
          (Array.fromFoldable (Map.values st2.restoredMap))
      recordNativeWarmState mbWarm loadedMetas saved newImpls
      pure Nothing
  case emittedResult of
    Just errMsg -> throwError (error errMsg)
    Nothing -> pure unit

stage1Name :: Stage1Native -> String
stage1Name = case _ of
  Stage1Restored e -> e.name
  Stage1Fresh o -> unwrap o.backendMod.name

translatePruned
  :: NativeCallbacks
  -> Stage2Result
  -> { name :: String
     , opt :: FreshOptNative
     , pruned :: { coreFnMod :: Module Ann, backendMod :: BackendModule }
     }
  -> Effect (Tuple String FreshTranslation)
translatePruned cb st2 item = do
  tr <- cb.translateBackend item.pruned.coreFnMod Map.empty item.pruned.backendMod
  pure $ Tuple item.name
    { tr
    , encodedImpls: item.opt.encodedImpls
    , postPboMeta: Just
        { unprunedBackend: item.opt.backendMod
        , postPboDeclRefs: fromMaybe Map.empty (Map.lookup item.name st2.freshRefs)
        , postPboState: cachedPostPboStateFor st2.postPboDemand item.name
        }
    }

toPending
  :: Map String FreshTranslation
  -> Map String NativeCache.LoadedEntry
  -> String
  -> Effect PendingNative
toPending translatedMap restoredMap name = case Map.lookup name translatedMap of
  Just fresh -> PendingFresh <$> Parallel.resolvedFuture fresh
  Nothing -> case Map.lookup name restoredMap of
    Just entry -> pure (PendingRestored entry)
    Nothing -> throwException (error ("Missing Post-PBO native entry for " <> name))
