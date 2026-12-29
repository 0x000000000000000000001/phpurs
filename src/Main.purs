-- | Load typed modules, invoke the optimizer and coordinate PHP file emission.
module Main (main, mainWithCache, mainWithToolchain) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.List (List)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust, isNothing)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Effect (Effect)
import Effect.Aff (Aff, runAff_, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error, message)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Main.Daemon as Daemon
import Main.Daemon.Snapshot (WarmRequestHandles)
import Main.Generate as Generate
import Main.Init as Init
import Main.Inputs as Inputs
import Main.Options as Options
import Main.Outputs as Outputs
import Main.Prepare as Prepare
import Main.Selection as Selection
import Main.Watch as Watch
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Node.Process as Process
import Phpurs.Analysis.PurlogDemand (formatDemandStats, pruneModuleWithDemand)
import Phpurs.Build.Cache as BuildCache
import Phpurs.Build.CacheKey (Toolchain, fingerprintBytes)
import Phpurs.Build.DaemonHost as DaemonHost
import Phpurs.Build.FfiDiagnostics as FfiDiagnostics
import Phpurs.Build.Inputs (LoadedInputs)
import Phpurs.Build.Metrics as Metrics
import Phpurs.Build.ModuleCache (CacheHooks, nativeCacheSupported)
import Phpurs.Build.Profile as Profile
import Phpurs.Build.WarmState (WarmBackendState)
import Phpurs.Frontend.MuHost.Dag as MuDag
import PureScript.Backend.Optimizer.CoreFn (Ann, Module)

main :: Effect Unit
main = run Nothing Nothing

-- | A development import has no immutable executable identity. Explicit hooks
-- | remain available for state-layer tests; the packaged CLI supplies Toolchain.
mainWithCache :: CacheHooks -> Effect Unit
mainWithCache cache = run Nothing (Just cache)

mainWithToolchain :: Toolchain -> Effect Unit
mainWithToolchain toolchain = run (Just toolchain) Nothing

foreign import cliArgs :: Effect (Array String)
foreign import exitFailure :: Effect Unit
foreign import exitSuccess :: Effect Unit
foreign import nativeHostIdentity :: Effect String

resolveToolchain :: Maybe Toolchain -> Boolean -> Effect (Maybe Toolchain)
resolveToolchain (Just tc) _ = pure (Just tc)
resolveToolchain Nothing true = pure Nothing
resolveToolchain Nothing false = do
  raw <- nativeHostIdentity
  pure case String.split (Pattern "|") raw of
    [ backendHex, runtimeVersion, platform, arch ] | backendHex /= "" ->
      Just
        { phpursVersion: Options.phpursVersion
        , pboVersion: "native-go"
        , backend: fingerprintBytes (Bytes.fromString backendHex UTF8)
        , nodeVersion: runtimeVersion
        , v8Version: "go-native"
        , platform
        , arch
        }
    _ -> Nothing

run :: Maybe Toolchain -> Maybe CacheHooks -> Effect Unit
run toolchain override = do
  argsRaw <- cliArgs
  let expandedArgs = Options.expandArgs argsRaw
  if Array.elem "--help" expandedArgs || Array.elem "-h" expandedArgs then
    Console.log Options.usageText
  else if
    Array.elem "--version" expandedArgs || Array.elem "-V" expandedArgs || Array.elem "-v"
      expandedArgs then
    Console.log ("phpurs " <> Options.phpursVersion)
  else case Array.uncons argsRaw of
    Just { head: "init", tail } ->
      Init.runInit exitFailure tail
    Just { head: "daemon", tail } ->
      Daemon.runDaemonCommand exitFailure (runBuildForDaemon toolchain) tail
    _ -> case Options.parseOptions expandedArgs of
      Left err -> do
        Console.error ("[phpurs] error: " <> err)
        exitFailure
      Right options ->
        dispatchBuild toolchain override argsRaw options

dispatchBuild
  :: Maybe Toolchain -> Maybe CacheHooks -> Array String -> Options.Options -> Effect Unit
dispatchBuild toolchain override argsRaw options = do
  useDaemon <-
    if isJust override then pure false
    else Daemon.shouldUseDaemon options
  if useDaemon then do
    dRes <- Daemon.runViaDaemonClient options.daemonSocket argsRaw
    if not dRes.fallback then
      DaemonHost.exitWithCode dRes.exitCode
    else
      runLocal toolchain override false options
  else
    runLocal toolchain override true options

runLocal
  :: Maybe Toolchain -> Maybe CacheHooks -> Boolean -> Options.Options -> Effect Unit
runLocal toolchain override allowDaemonTip options = do
  effectiveToolchain <- resolveToolchain toolchain options.noCache
  memoryCache <-
    if options.watchMode && not options.noCache then Just <$> Ref.new Map.empty
    else pure Nothing
  t0 <- Metrics.now
  let
    isOneShotCli = not options.watchMode && isNothing override
    runBuild =
      Metrics.measureWith options.quiet "backend total" \_ ->
        Profile.withProfile options.profileBuild \profile ->
          compile Nothing effectiveToolchain override memoryCache options profile
    onComplete = case _ of
      Right _ -> when isOneShotCli do
        t1 <- Metrics.now
        Daemon.maybeShowDaemonTip allowDaemonTip options (t1 - t0)
        exitSuccess
      Left err -> do
        Console.error ("[phpurs] error: " <> message err)
        exitFailure
  when isOneShotCli MuDag.enableBatchMode
  runAff_ onComplete $
    if options.watchMode then Watch.runWatch options runBuild
    else runBuild

runBuildForDaemon
  :: Maybe Toolchain -> Maybe WarmRequestHandles -> Options.Options -> Effect Int
runBuildForDaemon toolchain mbWarm options = do
  effectiveToolchain <- resolveToolchain toolchain options.noCache
  let
    runBuild =
      Metrics.measureWith options.quiet "backend total" \_ ->
        Profile.withProfile options.profileBuild \profile ->
          compile mbWarm effectiveToolchain Nothing Nothing options profile
  Daemon.runAffSync runBuild >>= case _ of
    Right _ -> pure 0
    Left err -> do
      Console.error ("[phpurs] error: " <> err)
      pure 1

compile
  :: Maybe WarmRequestHandles
  -> Maybe Toolchain
  -> Maybe CacheHooks
  -> Maybe BuildCache.MemoryCache
  -> Options.Options
  -> Profile.Profile
  -> Aff Unit
compile mbWarm toolchain override memoryCache options profile = do
  useNative <- liftEffect nativeCacheSupported
  noPurlogEnv <- liftEffect $ Process.lookupEnv "PHPURS_NO_PURLOG"
  noPostPboEnv <- liftEffect $ Process.lookupEnv "PHPURS_NO_POST_PBO_DEMAND"
  let
    usePurlog =
      not options.devMode
        && isJust options.args.mbMainModule
        && noPurlogEnv /= Just "1"
    usePostPboDemand =
      usePurlog && noPostPboEnv /= Just "1"
    lazyEligible = useNative && not options.noCache && not options.emitTcorefn
      && isJust toolchain
      && isNothing override
    mbFrontend = map _.frontend mbWarm
    mbBackend = map _.backend mbWarm
    trustFfi = case mbWarm of
      Just h -> h.trustFfiSnapshot
      Nothing -> false
  loaded <- Inputs.load mbFrontend mbBackend profile lazyEligible options
  let allModulesArray = Array.fromFoldable loaded.modules
  targetMainModules <- case Selection.selectTargetMains options.args.mbMainModule allModulesArray of
    Left msg -> throwError $ error msg
    Right mains -> pure mains
  let
    finalModules = Selection.selectModules targetMainModules loaded.modules
    detailed = options.verbose || options.profileBuild
  prepared <- Metrics.measureDetailed options.quiet detailed "prepare" \_ ->
    Prepare.prepare
      { profile
      , args: options.args
      , allModules: allModulesArray
      , finalModules
      , loaded
      , override
      , memoryCache
      , warmBackend: mbBackend
      , trustFfiSnapshot: trustFfi
      , toolchain
      , emission: options.emission
      , outputDir: options.outputDir
      , rewriteLimit: options.rewriteLimit
      , devMode: options.devMode
      , noCache: options.noCache
      , usePurlog: usePurlog && Array.length targetMainModules == 1
      , usePostPboDemand: usePostPboDemand && Array.length targetMainModules == 1
      }
  when (prepared.purlogDemand.enabled && detailed) $ liftEffect $
    Console.error (formatDemandStats prepared.purlogDemand)
  reportAndEmit mbBackend profile options detailed targetMainModules prepared.prunedFinalModules
    loaded
    prepared

reportAndEmit
  :: Maybe (Ref WarmBackendState)
  -> Profile.Profile
  -> Options.Options
  -> Boolean
  -> Array String
  -> List (Module Ann)
  -> LoadedInputs
  -> Prepare.Prepared
  -> Aff Unit
reportAndEmit mbBackend profile options detailed targetMainModules finalModules loaded prepared = do
  FfiDiagnostics.reportWarnings
    { quiet: options.quiet
    , strictWarnings: options.strictWarnings
    , censorCodes: options.censorCodes <> prepared.spagoCensorCodes
    }
    prepared.ffiWarnings
  let
    demand = prepared.purlogDemand
    activePrepareFresh =
      if demand.enabled then \m -> pruneModuleWithDemand demand <$> loaded.prepareFresh m
      else loaded.prepareFresh
    activeMaterializeAll =
      if demand.enabled then \ms -> map (pruneModuleWithDemand demand) <$> loaded.materializeAll ms
      else loaded.materializeAll
  readyModules <-
    if isJust prepared.nativeCache then pure finalModules
    else activeMaterializeAll finalModules
  Generate.generate mbBackend profile options prepared activePrepareFresh readyModules
  Metrics.measureDetailed options.quiet detailed "finalize" \_ ->
    Outputs.finalize
      { profile
      , refs: prepared.refs
      , cwd: prepared.cwd
      , outputDir: options.outputDir
      , emission: options.emission
      , mainModule: options.args.mbMainModule
      , autoloadPath: options.args.mbAutoloadPath
      , verbose: options.verbose
      , targetMainModules
      , finalModules
      , cacheable: loaded.cacheable
      }
  when (not options.quiet) $ liftEffect prepared.cache.report
