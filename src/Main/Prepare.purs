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
import Data.List (List)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect.Aff (Aff)
import Effect.Class (liftEffect)
import Effect.Exception (error, throwException)
import Node.Buffer as Buffer
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Node.FS.Aff as FS
import Node.Process as Process
import Phpurs.Build.Cache as BuildCache
import Phpurs.Build.CacheKey
  ( ForeignInput(..)
  , ModuleInput
  , Toolchain
  , fingerprintBytes
  , fingerprintString
  )
import Phpurs.Build.ComposerDiagnostics (checkComposerDiagnostics)
import Phpurs.Build.FfiDiagnostics (FfiWarning, checkForeignCaptures, readProjectCensorCodes)
import Phpurs.Build.Inputs (ForeignCapture, LoadedInputs)
import Phpurs.Build.ModuleCache (CacheHooks, nativeCacheSupported)
import Phpurs.Build.ModuleState (BuildRefs, Emission, newBuildRefs)
import Phpurs.Build.NativeCache as NativeCache
import Phpurs.Build.PackagePaths (PackagePaths, findForeignFile, resolvePackagePaths)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.Profile as Profile
import Phpurs.Foreign.NativeCallbacks as NativeCallbacks
import Phpurs.Foreign.Traversals as ForeignTraversals
import Phpurs.Frontend.MuHost.Fs as MuFs
import PureScript.Backend.Optimizer.App (CLIArgs, loadDirectives)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName, importName)
import PureScript.Backend.Optimizer.Directives.Defaults (defaultDirectives)
import PureScript.Backend.Optimizer.Semantics (InlineDirectiveMap)

type Config =
  { profile :: Profile.Profile
  , args :: CLIArgs
  , allModules :: Array (Module Ann)
  , finalModules :: List (Module Ann)
  , loaded :: LoadedInputs
  , override :: Maybe CacheHooks
  , memoryCache :: Maybe BuildCache.MemoryCache
  , toolchain :: Maybe Toolchain
  , emission :: Emission
  , outputDir :: String
  , rewriteLimit :: Int
  , devMode :: Boolean
  , noCache :: Boolean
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
  }

type CaptureEntry =
  { core :: Module Ann
  , ffi :: ForeignCapture
  }

prepare :: Config -> Aff Prepared
prepare config = do
  refs <- liftEffect newBuildRefs

  -- Package roots describe the loaded workspace, not just the optimized subset,
  -- so Composer dependency diagnostics see every package manifest in the build.
  let
    modulePaths = map _.path $ Array.sortWith _.name $
      map (\(Module m) -> { name: unwrap m.name, path: m.path }) config.allModules
  packagePaths <- liftEffect $ resolvePackagePaths { ffiDir: config.args.mbFfiDir, modulePaths }
  directives <- loadDirectives
  captureEntries <- captureAllForeign config.profile packagePaths.ffiRoots
    (Array.fromFoldable config.finalModules)
  cwd <- liftEffect Process.cwd
  let
    foreignSources = Map.fromFoldable $
      map (\{ core: Module m, ffi } -> Tuple m.name ffi.source) captureEntries
    contracts = deriveForeignContracts (config.loaded.cacheable && not config.devMode)
      captureEntries
    inputs = buildCacheInputs config.loaded captureEntries
  ffiCaptureWarnings <- liftEffect $ checkForeignCaptures captureEntries
  composerWarnings <- liftEffect $ Profile.measureEffect config.profile "composer" "" $
    checkComposerDiagnostics
      { cwd
      , autoloadPath: config.args.mbAutoloadPath
      , packageRoots: packagePaths.composerRoots
      , allModules: config.allModules
      , captures: captureEntries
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
    }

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
  :: LoadedInputs
  -> Array CaptureEntry
  -> Either String (Array ModuleInput)
buildCacheInputs loaded captures =
  if not loaded.cacheable then Left "Incomplete or duplicate module input"
  else
    note "Missing captured CoreFn fingerprint" $ traverse
      ( \{ core: Module m, ffi } -> do
          let name = unwrap m.name
          coreFn <- Map.lookup name loaded.fingerprints
          pure
            { name
            , coreFn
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
