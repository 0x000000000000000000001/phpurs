-- | Load typed modules, invoke the optimizer and coordinate PHP file emission.
module Main (main, mainWithCache, mainWithToolchain) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Effect (Effect)
import Effect.Aff (Aff, runAff_, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error, message)
import Main.Generate as Generate
import Main.Init as Init
import Main.Inputs as Inputs
import Main.Options as Options
import Main.Outputs as Outputs
import Main.Prepare as Prepare
import Main.Selection as Selection
import Phpurs.BuildProfile as Profile
import Phpurs.CacheKey (Toolchain)
import Phpurs.Metrics as Metrics
import Phpurs.ModuleCache (CacheHooks)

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
    _ ->
      runAff_ onComplete $ Metrics.measure "backend total" \_ ->
        Profile.withProfile (Array.elem "--profile-build" expandedArgs) \profile ->
          compile toolchain override expandedArgs profile
  where
  onComplete = case _ of
    Right _ -> pure unit
    Left err -> do
      Console.error ("[phpurs] error: " <> message err)
      exitFailure

compile :: Maybe Toolchain -> Maybe CacheHooks -> Array String -> Profile.Profile -> Aff Unit
compile toolchain override arguments profile = do
  options <- case Options.parseOptions arguments of
    Left message -> throwError $ error message
    Right parsed -> pure parsed
  loaded <- Inputs.load profile options
  let allModulesArray = Array.fromFoldable loaded.modules
  targetMainModules <- case Selection.selectTargetMains options.args.mbMainModule allModulesArray of
    Left message -> throwError $ error message
    Right mains -> pure mains
  let finalModules = Selection.selectModules targetMainModules loaded.modules
  prepared <- Metrics.measure "prepare" \_ ->
    Prepare.prepare
      { profile
      , args: options.args
      , allModules: allModulesArray
      , finalModules
      , loaded
      , override
      , toolchain
      , emission: options.emission
      , outputDir: options.outputDir
      , rewriteLimit: options.rewriteLimit
      , noCache: options.noCache
      }
  Generate.generate profile options prepared finalModules
  Metrics.measure "finalize" \_ ->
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
  liftEffect prepared.cache.report
