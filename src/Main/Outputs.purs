-- | Final PHP output emission: entrypoints, bundles, runtime, and
-- | bounded cleanup of obsolete owned files.
module Main.Outputs (Config, finalize) where

import Prelude

import Data.Array as Array
import Data.Foldable (for_)
import Data.List (List)
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Effect.Aff (Aff)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Ref as Ref
import Main.Selection as Selection
import Phpurs.Build.ModuleState (BuildRefs, Emission)
import Phpurs.Build.OutputManifest (OutputKind(..), finalizeOutputs, writeOutput)
import Phpurs.Build.Profile as Profile
import Phpurs.Frontend.MuHost as MuHost
import Phpurs.Printer.EntryPoint (printBundleFile, printModularEntryPoint)
import Phpurs.Printer.Runtime as Runtime
import PureScript.Backend.Optimizer.CoreFn (Module(..), ModuleName(..))

type Config a =
  { profile :: Profile.Profile
  , refs :: BuildRefs
  , cwd :: String
  , outputDir :: String
  , emission :: Emission
  , mainModule :: Maybe String
  , autoloadPath :: Maybe String
  , verbose :: Boolean
  , targetMainModules :: Array String
  , finalModules :: List (Module a)
  , cacheable :: Boolean
  }

finalize :: forall a. Config a -> Aff Unit
finalize config = do
  let
    refs = config.refs
    outputDir = config.outputDir
    emission = config.emission
    finalModules = config.finalModules
    finalModulesArray = Array.fromFoldable finalModules
    singleTarget = Array.length config.targetMainModules == 1
    closure = if singleTarget then Map.empty else Selection.moduleClosure finalModules
  arities <- liftEffect $ Ref.read refs.globalAritiesRef
  when (emission.emitModules && not (List.null finalModules)) do
    void $ liftEffect $ MuHost.mkdirAll outputDir
    Profile.measureAff config.profile "php.write" "" \_ ->
      writeOutput refs.outputs outputDir ModularOutput "runtime.php" Runtime.sharedRuntimeFile

  for_ config.targetMainModules
    (emitMainTarget config arities singleTarget closure finalModulesArray)

  when (emission.emitBundle && config.mainModule == Nothing) do
    void $ liftEffect $ MuHost.mkdirAll outputDir
    bundleContent <- liftEffect $ Ref.read refs.bundleContentRef
    Profile.measureAff config.profile "php.write" "" \_ ->
      writeOutput refs.outputs outputDir BundleOutput "bundle.php" bundleContent

  Profile.measureAff config.profile "cleanup" "" \_ ->
    liftEffect $ finalizeOutputs refs.outputs outputDir emission config.cacheable

emitMainTarget
  :: forall a
   . Config a
  -> Map String Int
  -> Boolean
  -> Map ModuleName (Set ModuleName)
  -> Array (Module a)
  -> String
  -> Aff Unit
emitMainTarget config arities singleTarget closure finalModulesArray mainMod = do
  let
    refs = config.refs
    outputDir = config.outputDir
    emission = config.emission
    entryPoint =
      { mainModule: mainMod
      , outputDir
      , cwd: config.cwd
      , autoloadPath: config.autoloadPath
      , arities
      }
    reachableSet =
      if singleTarget then Set.empty
      else Selection.reachableFrom closure [ ModuleName mainMod ]
    reachableModules =
      if singleTarget then finalModulesArray
      else Array.filter (\(Module m) -> Set.member m.name reachableSet) finalModulesArray
  when (emission.emitBundle || emission.emitModules)
    $ void
    $ liftEffect
    $ MuHost.mkdirAll (outputDir <> "/" <> mainMod)
  when emission.emitBundle do
    bundleBody <- case config.mainModule of
      Just _ -> do
        parts <- liftEffect $ Ref.read refs.bundleModulesRef
        let
          bundleSelected =
            if singleTarget then parts
            else Array.filter (\item -> Set.member item.name reachableSet) parts
        pure $ String.joinWith "\n" (map (\item -> item.code <> "\n") bundleSelected)
      Nothing -> do
        raw <- liftEffect $ Ref.read refs.bundleContentRef
        pure $ fromMaybe raw (String.stripPrefix (Pattern Runtime.bundleHeader) raw)
    code <- liftEffect $ Profile.measurePure config.profile "print" mainMod \_ ->
      printBundleFile entryPoint Runtime.bundleHeader bundleBody
    Profile.measureAff config.profile "php.write" mainMod \_ ->
      writeOutput refs.outputs outputDir BundleOutput (mainMod <> "/main.bundle.php") code
  when emission.emitModules do
    modEntryPoint <- liftEffect $ Profile.measurePure config.profile "print" mainMod \_ ->
      printModularEntryPoint entryPoint (map (\(Module m) -> m.name) reachableModules)
    when config.verbose $ liftEffect $ Console.log $ "Generating main.mod.php for " <> mainMod
    Profile.measureAff config.profile "php.write" mainMod \_ ->
      writeOutput refs.outputs outputDir ModularOutput (mainMod <> "/main.mod.php") modEntryPoint
