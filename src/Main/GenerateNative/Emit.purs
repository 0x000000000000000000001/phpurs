-- | Shared canonical arity resolution, PHP emission, and cache finalization
-- | for the native build driver (both 1-stage and 3-stage Post-PBO paths).
module Main.GenerateNative.Emit
  ( NativeCallbacks
  , FreshPostPboMeta
  , FreshTranslation
  , PendingNative(..)
  , ReadyNative(..)
  , EmittedNative
  , resolveNativeCanonical
  , emitEntries
  , finalizeNative
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldM)
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.String as String
import Data.Traversable (traverse)
import Effect (Effect)
import Effect.Aff (Aff)
import Effect.Exception (error, throwException)
import Effect.Ref as Ref
import Main.Options (Options)
import Main.Prepare (Prepared)
import Phpurs.Analysis.PurlogDemand (CachedPostPboState)
import Phpurs.Build.CacheBin as Bin
import Phpurs.Build.CacheWire (EncodedImpls)
import Phpurs.Build.FileEmission as FileEmission
import Phpurs.Build.ModuleState
  ( ModuleState
  , TranslatedModule
  , printModuleState
  , supportsEmission
  , withPostPboState
  )
import Phpurs.Build.NativeCache as NativeCache
import Phpurs.Build.OutputManifest (rememberOutputHash)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.Profile as Profile
import PureScript.Backend.Optimizer.Builder (BuildEnv, BuildOptions)
import PureScript.Backend.Optimizer.Convert (BackendModule, OptimizationSteps)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module, ModuleName(..))
import PureScript.Backend.Optimizer.Observation as Observation
import Purlog.Demand (DeclRef)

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

type FreshPostPboMeta =
  { unprunedBackend :: BackendModule
  , postPboDeclRefs :: Map String (Array DeclRef)
  , postPboState :: CachedPostPboState
  }

type FreshTranslation =
  { tr :: TranslatedModule
  , encodedImpls :: Maybe EncodedImpls
  , postPboMeta :: Maybe FreshPostPboMeta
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
  ReadyFresh { tr, encodedImpls, postPboMeta } -> do
    let name = unwrap tr.backend.name
    st0 <- Profile.measurePure cb.profile "print" name \_ ->
      printModuleState cb.options.emission tr
    let
      st = case postPboMeta of
        Nothing -> st0
        Just pm -> withPostPboState pm.unprunedBackend pm.postPboDeclRefs pm.postPboState st0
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
