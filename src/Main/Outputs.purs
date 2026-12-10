-- | Final PHP output emission: entrypoints, bundles, runtime, Composer and
-- | bounded cleanup of obsolete owned files.
module Main.Outputs (Config, finalize) where

import Prelude

import Data.Array as Array
import Data.Foldable (for_)
import Data.List (List)
import Data.List as List
import Data.Map (Map)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Effect.Aff (Aff)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Ref as Ref
import Main.Selection as Selection
import Phpurs.Build.ComposerMerge (mergeComposers)
import Phpurs.Build.ModuleState (BuildRefs, Emission)
import Phpurs.Build.OutputManifest (OutputKind(..), finalizeOutputs, writeOutput)
import Phpurs.Build.Profile as Profile
import Phpurs.Frontend.MuHost as MuHost
import Phpurs.Printer.EntryPoint (printBundleEntryPoint, printModularEntryPoint)
import Phpurs.Printer.Runtime as Runtime
import PureScript.Backend.Optimizer.CoreFn (Module(..), ModuleName(..))

type Config a =
  { profile :: Profile.Profile
  , refs :: BuildRefs
  , outputDir :: String
  , emission :: Emission
  , mainModule :: Maybe String
  , autoloadPath :: Maybe String
  , verbose :: Boolean
  , targetMainModules :: Array String
  , finalModules :: List (Module a)
  , composerRoots :: Array String
  , cacheable :: Boolean
  }

finalize :: forall a. Config a -> Aff Unit
finalize config = do
  let
    refs = config.refs
    outputDir = config.outputDir
    emission = config.emission
    finalModules = config.finalModules
    closure = Selection.moduleClosure finalModules
    finalModulesArray = Array.fromFoldable finalModules
  arities <- liftEffect $ Ref.read refs.globalAritiesRef
  when (emission.emitModules && not (List.null finalModules)) do
    void $ liftEffect $ MuHost.mkdirAll outputDir
    Profile.measureAff config.profile "php.write" "" \_ ->
      writeOutput refs.outputs outputDir ModularOutput "runtime.php" Runtime.sharedRuntimeFile

  for_ config.targetMainModules (emitMainTarget config arities closure finalModulesArray)

  when (emission.emitBundle && config.mainModule == Nothing) do
    void $ liftEffect $ MuHost.mkdirAll outputDir
    bundleContent <- liftEffect $ Ref.read refs.bundleContentRef
    Profile.measureAff config.profile "php.write" "" \_ ->
      writeOutput refs.outputs outputDir BundleOutput "bundle.php" bundleContent

  Profile.measureAff config.profile "composer" "" \_ ->
    liftEffect $ mergeComposers { outputDir, packageRoots: config.composerRoots }
  Profile.measureAff config.profile "cleanup" "" \_ ->
    liftEffect $ finalizeOutputs refs.outputs outputDir emission config.cacheable

emitMainTarget
  :: forall a
   . Config a
  -> Map String Int
  -> Map ModuleName (Set ModuleName)
  -> Array (Module a)
  -> String
  -> Aff Unit
emitMainTarget config arities closure finalModulesArray mainMod = do
  let
    refs = config.refs
    outputDir = config.outputDir
    emission = config.emission
    entryPoint = { mainModule: mainMod, autoloadPath: config.autoloadPath, arities }
    reachableSet = Selection.reachableFrom closure [ ModuleName mainMod ]
    reachableModules = Array.filter (\(Module m) -> Set.member m.name reachableSet)
      finalModulesArray
  when (emission.emitBundle || emission.emitModules)
    $ void
    $ liftEffect
    $ MuHost.mkdirAll (outputDir <> "/" <> mainMod)
  when emission.emitBundle do
    bundleContent <- case config.mainModule of
      Just _ -> do
        parts <- liftEffect $ Ref.read refs.bundleModulesRef
        let bundleSelected = Array.filter (\item -> Set.member item.name reachableSet) parts
        pure $ Runtime.bundleHeader <> String.joinWith "\n"
          (map (\item -> item.code <> "\n") bundleSelected)
      Nothing -> liftEffect $ Ref.read refs.bundleContentRef
    code <- liftEffect $ Profile.measurePure config.profile "print" mainMod \_ ->
      bundleContent <> "\n" <> printBundleEntryPoint entryPoint
    Profile.measureAff config.profile "php.write" mainMod \_ ->
      writeOutput refs.outputs outputDir BundleOutput (mainMod <> "/main.bundle.php") code
  when emission.emitModules do
    modEntryPoint <- liftEffect $ Profile.measurePure config.profile "print" mainMod \_ ->
      printModularEntryPoint entryPoint (map (\(Module m) -> m.name) reachableModules)
    when config.verbose $ liftEffect $ Console.log $ "Generating main.mod.php for " <> mainMod
    Profile.measureAff config.profile "php.write" mainMod \_ ->
      writeOutput refs.outputs outputDir ModularOutput (mainMod <> "/main.mod.php") modEntryPoint
