-- | Load typed modules, invoke the optimizer and coordinate PHP file emission.
module Main (main, mainWithCache, mainWithToolchain) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Effect (Effect)
import Effect.Aff (Aff, runAff_, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error, message)
import Effect.Ref as Ref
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
import Phpurs.Build.Cache as BuildCache
import Phpurs.Build.FfiDiagnostics as FfiDiagnostics
import Phpurs.Build.Profile as Profile
import Phpurs.Build.CacheKey (Toolchain, fingerprintBytes)
import Phpurs.Build.Metrics as Metrics
import Phpurs.Build.ModuleCache (CacheHooks)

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
  -- Match the shared parser's handling of grouped Spago backend arguments.
  let expandedArgs = Array.concatMap (String.split (Pattern " ")) argsRaw
  if Array.elem "--help" expandedArgs || Array.elem "-h" expandedArgs then
    Console.log Options.usageText
  else if
    Array.elem "--version" expandedArgs || Array.elem "-V" expandedArgs || Array.elem "-v"
      expandedArgs then
    Console.log ("phpurs " <> Options.phpursVersion)
  else case Array.uncons argsRaw of
    Just { head: "init", tail } ->
      Init.runInit exitFailure tail
    _ -> case Options.parseOptions expandedArgs of
      Left err -> do
        Console.error ("[phpurs] error: " <> err)
        exitFailure
      Right options -> do
        effectiveToolchain <- resolveToolchain toolchain options.noCache
        memoryCache <-
          if options.watchMode && not options.noCache then Just <$> Ref.new Map.empty
          else pure Nothing
        let
          runBuild =
            Metrics.measureWith options.quiet "backend total" \_ ->
              Profile.withProfile options.profileBuild \profile ->
                compile effectiveToolchain override memoryCache options profile
        runAff_ onComplete $
          if options.watchMode then Watch.runWatch options runBuild
          else runBuild
  where
  onComplete = case _ of
    Right _ -> pure unit
    Left err -> do
      Console.error ("[phpurs] error: " <> message err)
      exitFailure

compile
  :: Maybe Toolchain
  -> Maybe CacheHooks
  -> Maybe BuildCache.MemoryCache
  -> Options.Options
  -> Profile.Profile
  -> Aff Unit
compile toolchain override memoryCache options profile = do
  loaded <- Inputs.load profile options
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
      , toolchain
      , emission: options.emission
      , outputDir: options.outputDir
      , rewriteLimit: options.rewriteLimit
      , devMode: options.devMode
      , noCache: options.noCache
      }
  FfiDiagnostics.reportWarnings
    { quiet: options.quiet
    , strictWarnings: options.strictWarnings
    , censorCodes: options.censorCodes
    }
    prepared.ffiWarnings
  Generate.generate profile options prepared finalModules
  Metrics.measureDetailed options.quiet detailed "finalize" \_ ->
    Outputs.finalize
      { profile
      , refs: prepared.refs
      , outputDir: options.outputDir
      , emission: options.emission
      , mainModule: options.args.mbMainModule
      , autoloadPath: options.args.mbAutoloadPath
      , verbose: options.verbose
      , targetMainModules
      , finalModules
      , composerRoots: prepared.packagePaths.composerRoots
      , cacheable: loaded.cacheable
      }
  when (not options.quiet) $ liftEffect prepared.cache.report
