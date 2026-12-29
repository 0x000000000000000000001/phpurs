-- | Capture FFI inputs, resolve package roots, build callback evidence and
-- | prepare the persistent cache for one build.
module Main.Prepare
  ( Config
  , Prepared
  , prepare
  ) where

import Prelude

import Control.Parallel (parTraverse)
import Data.Array as Array
import Data.Either (Either(..), note)
import Data.Foldable (for_)
import Data.List (List)
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect.Aff (Aff)
import Effect.Class (liftEffect)
import Effect.Exception (error, throwException)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Node.Buffer as Buffer
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Node.FS.Aff as FS
import Node.Process as Process
import Phpurs.Analysis.PurlogDemand
  ( applyDemandToCaptures
  , buildBaseFactsMap
  , computePhpDemandFromFacts
  , tagDemandFingerprint
  )
import Phpurs.Build.Cache as BuildCache
import Phpurs.Build.CacheKey
  ( ForeignInput(..)
  , ModuleInput
  , Toolchain
  , fingerprintBytes
  , fingerprintString
  )
import Phpurs.Build.FfiDiagnostics (FfiWarning, checkForeignCaptures, readProjectCensorCodes)
import Phpurs.Build.Inputs (ForeignCapture, LoadedInputs)
import Phpurs.Build.ModuleCache (CacheHooks, nativeCacheSupported)
import Phpurs.Build.ModuleState (BuildRefs, Emission, newBuildRefs)
import Phpurs.Build.NativeCache as NativeCache
import Phpurs.Build.PackagePaths (PackagePaths, findForeignFile)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.Profile as Profile
import Phpurs.Build.WarmState
  ( WarmBackendState
  , checkComposerCached
  , loadDirectivesCached
  , resolvePackagePathsCached
  )
import Phpurs.Foreign.NativeCallbacks as NativeCallbacks
import Phpurs.Foreign.Traversals as ForeignTraversals
import Phpurs.Frontend.MuHost.Fs as MuFs
import PureScript.Backend.Optimizer.App (CLIArgs)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName, importName)
import PureScript.Backend.Optimizer.Directives.Defaults (defaultDirectives)
import PureScript.Backend.Optimizer.Semantics (InlineDirectiveMap)
import Purlog.Demand (DemandResult, ModuleFacts, emptyDemand)

type Config =
  { profile :: Profile.Profile
  , args :: CLIArgs
  , allModules :: Array (Module Ann)
  , finalModules :: List (Module Ann)
  , loaded :: LoadedInputs
  , override :: Maybe CacheHooks
  , memoryCache :: Maybe BuildCache.MemoryCache
  , warmBackend :: Maybe (Ref WarmBackendState)
  , trustFfiSnapshot :: Boolean
  , toolchain :: Maybe Toolchain
  , emission :: Emission
  , outputDir :: String
  , rewriteLimit :: Int
  , devMode :: Boolean
  , noCache :: Boolean
  , usePurlog :: Boolean
  , usePostPboDemand :: Boolean
  }

type Prepared =
  { refs :: BuildRefs
  , cwd :: String
  , directives :: InlineDirectiveMap
  , packagePaths :: PackagePaths
  , foreignSources :: Map ModuleName String
  , nativeCallbacks :: NativeCallbacks.Callbacks
  , traversals :: ForeignTraversals.Traversals
  , ffiWarnings :: Array FfiWarning
  , spagoCensorCodes :: Array String
  , cache :: BuildCache.CacheSession
  , nativeCache :: Maybe NativeCache.NativeSession
  , purlogDemand :: DemandResult
  , usePostPboDemand :: Boolean
  , demandFacts :: Map String ModuleFacts
  , prunedFinalModules :: List (Module Ann)
  }

type CaptureEntry =
  { core :: Module Ann
  , ffi :: ForeignCapture
  }

prepare :: Config -> Aff Prepared
prepare config = do
  refs <- liftEffect newBuildRefs
  packagePaths <-
    resolvePackagePathsCached config.warmBackend config.trustFfiSnapshot config.args.mbFfiDir
      config.allModules
  directives <- loadDirectivesCached config.warmBackend
  { entries: captureEntries, allHits: allFfiHits } <-
    captureAllForeignCached config packagePaths.ffiRoots (Array.fromFoldable config.finalModules)
  cwd <- liftEffect Process.cwd
  let
    foreignSources = Map.fromFoldable $
      map (\{ core: Module m, ffi } -> Tuple m.name ffi.source) captureEntries
    demandPlan = applyDemand config captureEntries foreignSources
    usePostPboDemand = config.usePostPboDemand && demandPlan.purlogDemand.enabled
    contracts = deriveForeignContracts (config.loaded.cacheable && not config.devMode)
      demandPlan.activeCaptures
    inputs = buildCacheInputs usePostPboDemand demandPlan.purlogDemand config.loaded
      demandPlan.activeCaptures
  ffiCaptureWarnings <- liftEffect $ checkForeignCaptures demandPlan.activeCaptures
  composerWarnings <- liftEffect $ checkComposerCached
    { warmBackend: config.warmBackend
    , trustSnapshot: config.trustFfiSnapshot
    , allFfiHits
    , profile: config.profile
    , cwd
    , autoloadPath: config.args.mbAutoloadPath
    , composerRoots: packagePaths.composerRoots
    , allModules: config.allModules
    , captures: demandPlan.activeCaptures
    }
  let ffiWarnings = ffiCaptureWarnings <> composerWarnings
  spagoCensorCodes <-
    if Array.null ffiWarnings then pure []
    else liftEffect $ readProjectCensorCodes cwd
  cachePrep <- Profile.measureAff config.profile "cache.plan" "" \_ ->
    prepareCacheSession config cwd packagePaths directives contracts inputs
  pure
    { refs
    , cwd
    , directives
    , packagePaths
    , foreignSources
    , nativeCallbacks: contracts.nativeCallbacks
    , traversals: contracts.traversals
    , ffiWarnings
    , spagoCensorCodes
    , cache: cachePrep.cache
    , nativeCache: cachePrep.nativeCache
    , purlogDemand: demandPlan.purlogDemand
    , usePostPboDemand
    , demandFacts: demandPlan.demandFacts
    , prunedFinalModules: demandPlan.prunedFinalModules
    }

applyDemand
  :: Config
  -> Array CaptureEntry
  -> Map ModuleName String
  -> { purlogDemand :: DemandResult
     , demandFacts :: Map String ModuleFacts
     , activeCaptures :: Array CaptureEntry
     , prunedFinalModules :: List (Module Ann)
     }
applyDemand config captureEntries foreignSources =
  let
    finalArr = Array.fromFoldable config.finalModules
    demandFacts =
      if config.usePurlog then buildBaseFactsMap finalArr config.loaded.demandFacts
      else Map.empty
    purlogDemand =
      if config.usePurlog then
        computePhpDemandFromFacts config.args.mbMainModule
          (map (\(Module m) -> unwrap m.name) finalArr)
          demandFacts
          foreignSources
      else emptyDemand
    activeCaptures = applyDemandToCaptures purlogDemand captureEntries
    prunedFinalModules =
      if purlogDemand.enabled then List.fromFoldable (map _.core activeCaptures)
      else config.finalModules
  in
    { purlogDemand, demandFacts, activeCaptures, prunedFinalModules }

captureAllForeignCached
  :: Config
  -> Array String
  -> Array (Module Ann)
  -> Aff { entries :: Array CaptureEntry, allHits :: Boolean }
captureAllForeignCached config roots mods = do
  let
    rootsKey = String.joinWith "\x00" roots
    modKey (Module m) = unwrap m.name <> "\x00" <> m.path
  cachedMap <- liftEffect case config.warmBackend of
    Just r | config.trustFfiSnapshot -> do
      wb <- Ref.read r
      pure (if wb.ffiRootsKey == rootsKey then wb.ffiByMod else Map.empty)
    _ -> pure Map.empty
  let
    withForeign = Array.filter (\(Module m) -> not (Map.isEmpty m.foreign)) mods
    missingMods = Array.filter (\m -> not (Map.member (modKey m) cachedMap)) withForeign
  freshEntries <-
    if Array.null missingMods then pure []
    else captureAllForeign config.profile roots missingMods
  let
    freshMap = Map.fromFoldable (map (\e -> Tuple (modKey e.core) e.ffi) freshEntries)
    mergedMap = Map.union freshMap cachedMap
    noFfi = { input: NoForeign, source: "" }
    entries = map
      ( \m@(Module core) ->
          let
            ffi =
              if Map.isEmpty core.foreign then noFfi
              else fromMaybe noFfi (Map.lookup (modKey m) mergedMap)
          in
            { core: m, ffi }
      )
      mods
  liftEffect $ for_ config.warmBackend \r ->
    Ref.modify_ (\wb -> wb { ffiRootsKey = rootsKey, ffiByMod = mergedMap }) r
  pure { entries, allHits: Array.null missingMods && not (Map.isEmpty cachedMap) }

-- | Resolve and read foreign `.php` files in parallel for the subset of modules
-- | that declare foreign imports, keeping modules without foreign imports
-- | zero-cost. On the native Go host, locate and read in one worker pass to
-- | avoid per-file `Aff` fiber overhead while preserving exact raw bytes.
captureAllForeign
  :: Profile.Profile -> Array String -> Array (Module Ann) -> Aff (Array CaptureEntry)
captureAllForeign profile roots mods = do
  jobs <- liftEffect Parallel.defaultJobs
  useNative <- liftEffect nativeCacheSupported
  let
    withForeign = Array.filter (\(Module m) -> not (Map.isEmpty m.foreign)) mods
  readPairs <-
    if useNative then liftEffect $ Parallel.parMapEffect jobs (captureOneNative profile roots)
      withForeign
    else captureManyJs profile jobs roots withForeign
  let
    ffiMap = Map.fromFoldable readPairs
    noFfi = { input: NoForeign, source: "" }
  pure $ map
    ( \m@(Module core) ->
        let
          ffi =
            if Map.isEmpty core.foreign then noFfi
            else case Map.lookup (unwrap core.name) ffiMap of
              Just found -> found
              Nothing -> noFfi
        in
          { core: m, ffi }
    )
    mods
  where
  captureOneNative prof rs (Module m) =
    let
      name = unwrap m.name
    in
      Profile.measureEffect prof "ffi" name do
        mbFile <- findForeignFile rs name m.path
        case mbFile of
          Nothing -> pure (Tuple name { input: MissingForeign, source: "" })
          Just file -> do
            res <- MuFs.readTextFile file
            if res.ok then do
              let bytes = Bytes.fromString res.value UTF8
              pure $ Tuple name
                { input: ForeignSource file (fingerprintBytes bytes), source: res.value }
            else throwException
              (error ("Failed to read PHP FFI file " <> file <> ": " <> res.error))

captureManyJs
  :: Profile.Profile
  -> Int
  -> Array String
  -> Array (Module Ann)
  -> Aff (Array (Tuple String ForeignCapture))
captureManyJs profile jobs roots withForeign = do
  located <- liftEffect $ Parallel.parMapEffect jobs
    ( \(Module m) -> Profile.measureEffect profile "ffi" (unwrap m.name) do
        mbFile <- findForeignFile roots (unwrap m.name) m.path
        pure (Tuple (unwrap m.name) mbFile)
    )
    withForeign
  parTraverse
    ( \(Tuple name mbFile) -> case mbFile of
        Nothing -> pure (Tuple name { input: MissingForeign, source: "" })
        Just file -> do
          ffi <- Profile.measureAff profile "ffi" name \_ -> do
            buffer <- FS.readFile file
            bytes <- liftEffect (Buffer.unsafeFreeze buffer)
            pure
              { input: ForeignSource file (fingerprintBytes bytes)
              , source: Bytes.toString UTF8 bytes
              }
          pure (Tuple name ffi)
    )
    located

-- | Use the same captured source/signature as codegen and cache identity.
-- | Reconstruct this evidence even when its module will be a cache hit.
deriveForeignContracts
  :: Boolean
  -> Array CaptureEntry
  -> { nativeCallbacks :: NativeCallbacks.Callbacks, traversals :: ForeignTraversals.Traversals }
deriveForeignContracts false _ = { nativeCallbacks: Set.empty, traversals: Set.empty }
deriveForeignContracts true captureEntries =
  { nativeCallbacks: Set.unions $
      map (\{ core: Module m, ffi } -> NativeCallbacks.fromForeign m.name m.foreign ffi.source)
        captureEntries
  , traversals: Set.unions $
      map (\{ core: Module m, ffi } -> ForeignTraversals.fromForeign m.name m.foreign ffi.source)
        captureEntries
  }

buildCacheInputs
  :: Boolean
  -> DemandResult
  -> LoadedInputs
  -> Array CaptureEntry
  -> Either String (Array ModuleInput)
buildCacheInputs usePostPbo demand loaded captures =
  if not loaded.cacheable then Left "Incomplete or duplicate module input"
  else note "Missing captured CoreFn fingerprint" $ traverse
    ( \{ core: Module m, ffi } -> do
        let name = unwrap m.name
        rawCoreFn <- Map.lookup name loaded.fingerprints
        pure
          { name
          , coreFn: tagDemandFingerprint usePostPbo demand name rawCoreFn
          , foreignInput: ffi.input
          , dependencies: map (unwrap <<< importName) m.imports
          }
    )
    captures

prepareCacheSession
  :: Config
  -> String
  -> PackagePaths
  -> InlineDirectiveMap
  -> { nativeCallbacks :: NativeCallbacks.Callbacks, traversals :: ForeignTraversals.Traversals }
  -> Either String (Array ModuleInput)
  -> Aff { cache :: BuildCache.CacheSession, nativeCache :: Maybe NativeCache.NativeSession }
prepareCacheSession config cwd packagePaths directives contracts inputs =
  case config.override, config.toolchain of
    Just hooks, _ ->
      pure { cache: { hooks, sync: Nothing, report: pure unit }, nativeCache: Nothing }
    _, Just identity | not config.noCache -> liftEffect do
      let directivesFp = fingerprintBytes (Bytes.fromString defaultDirectives UTF8)
      useNative <- nativeCacheSupported
      if useNative then do
        mbNative <- NativeCache.prepareNativeCache
          { toolchain: identity
          , outputDir: config.outputDir
          , emission: config.emission
          , rewriteLimit: config.rewriteLimit
          , devMode: config.devMode
          , directivesHash: fingerprintString directivesFp
          , baseDirectives: directives
          , nativeCallbacks: contracts.nativeCallbacks
          , traversals: contracts.traversals
          }
          inputs
        pure case mbNative of
          Just nc -> { cache: BuildCache.disabled { report = nc.report }, nativeCache: Just nc }
          Nothing -> { cache: BuildCache.disabled, nativeCache: Nothing }
      else do
        session <- BuildCache.prepareCacheWithMemory
          config.memoryCache
          { toolchain: identity
          , options:
              { cwd
              , outputDir: config.outputDir
              , ffiRoots: packagePaths.ffiRoots
              , emitModules: config.emission.emitModules
              , emitBundle: config.emission.emitBundle
              , mainModule: config.args.mbMainModule
              , autoloadPath: config.args.mbAutoloadPath
              , rewriteLimit: config.rewriteLimit
              , devMode: config.devMode
              }
          , directives: directivesFp
          }
          inputs
        pure { cache: session, nativeCache: Nothing }
    _, _ -> pure { cache: BuildCache.disabled, nativeCache: Nothing }
