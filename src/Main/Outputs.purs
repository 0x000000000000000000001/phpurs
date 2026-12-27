-- | Final PHP output emission: entrypoints, bundles, runtime, and
-- | bounded cleanup of obsolete owned files.
module Main.Outputs (Config, finalize) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl, for_)
import Data.List (List)
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect)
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
import Phpurs.Printer.File (isModuleReferenced, stripRequireHeader)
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
    closure = Selection.moduleClosure finalModules
  arities <- liftEffect $ Ref.read refs.globalAritiesRef
  when (emission.emitModules && not (List.null finalModules)) do
    void $ liftEffect $ MuHost.mkdirAll outputDir
    Profile.measureAff config.profile "php.write" "" \_ ->
      writeOutput refs.outputs outputDir ModularOutput "runtime.php" Runtime.sharedRuntimeFile

  for_ config.targetMainModules
    (emitMainTarget config arities closure finalModulesArray)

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
  -> Map ModuleName (Set ModuleName)
  -> Array (Module a)
  -> String
  -> Aff Unit
emitMainTarget config arities closure finalModulesArray mainMod = do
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
  reachableSet <- liftEffect $ computeRuntimeReachable config closure finalModulesArray mainMod
  let
    reachableModules = Array.filter (\(Module m) -> Set.member m.name reachableSet)
      finalModulesArray
  when (emission.emitBundle || emission.emitModules)
    $ void
    $ liftEffect
    $ MuHost.mkdirAll (outputDir <> "/" <> mainMod)
  when emission.emitBundle do
    bundleBody <- case config.mainModule of
      Just _ -> do
        parts <- liftEffect $ Ref.read refs.bundleModulesRef
        let
          bundleSelected = Array.filter (\item -> Set.member item.name reachableSet) parts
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

-- | Compute the exact transitive set of compiled modules actually referenced in
-- | emitted PHP starting from `mainMod`, pruning dead/inlined stdlib modules.
computeRuntimeReachable
  :: forall a
   . Config a
  -> Map ModuleName (Set ModuleName)
  -> Array (Module a)
  -> String
  -> Effect (Set ModuleName)
computeRuntimeReachable config coreFnClosure finalModulesArray mainMod = do
  modularMap <- Ref.read config.refs.modularCodeRef
  bundleParts <- Ref.read config.refs.bundleModulesRef
  let
    bundleMap = Map.fromFoldable (map (\p -> Tuple p.name p.code) bundleParts)
    specs = map
      (\(Module m) -> { name: m.name, segs: String.split (Pattern ".") (unwrap m.name) })
      finalModulesArray
    knownSet = Set.fromFoldable (map _.name specs)
    root = ModuleName mainMod
    coreFnReachable = Selection.reachableFrom coreFnClosure [ root ]
  if not (Set.member root knownSet) then
    pure coreFnReachable
  else do
    eagerMissing <- findMissingFfiModules config.outputDir config.emission.emitModules modularMap
      bundleMap
      (Array.filter (\m -> Set.member m coreFnReachable && m /= root) (map _.name specs))
    let
      roots = Array.cons root eagerMissing
    bfsRuntime config.outputDir config.emission.emitModules modularMap bundleMap coreFnClosure specs
      (Set.fromFoldable roots)
      roots

findMissingFfiModules
  :: String
  -> Boolean
  -> Map ModuleName String
  -> Map ModuleName String
  -> Array ModuleName
  -> Effect (Array ModuleName)
findMissingFfiModules outputDir emitModules modularMap bundleMap candidates = do
  checked <- traverse checkOne candidates
  pure (Array.catMaybes checked)
  where
  checkOne modName = do
    mbCode <- loadModulePhp outputDir emitModules modularMap bundleMap modName
    pure case mbCode of
      Just code | String.contains (Pattern "Missing PHP FFI export:") code -> Just modName
      _ -> Nothing

bfsRuntime
  :: String
  -> Boolean
  -> Map ModuleName String
  -> Map ModuleName String
  -> Map ModuleName (Set ModuleName)
  -> Array { name :: ModuleName, segs :: Array String }
  -> Set ModuleName
  -> Array ModuleName
  -> Effect (Set ModuleName)
bfsRuntime outputDir emitModules modularMap bundleMap coreFnClosure specs = go
  where
  go visited queue = case Array.uncons queue of
    Nothing -> pure visited
    Just { head: cur, tail } -> do
      mbCode <- loadModulePhp outputDir emitModules modularMap bundleMap cur
      let
        deps = case mbCode of
          Just code ->
            let
              body = stripRequireHeader code
            in
              Array.mapMaybe
                ( \s ->
                    if
                      s.name /= cur && not (Set.member s.name visited)
                        && isModuleReferenced s.segs body then Just s.name
                    else Nothing
                )
                specs
          Nothing ->
            case Map.lookup cur coreFnClosure of
              Nothing -> []
              Just ds -> Array.filter (\d -> not (Set.member d visited)) (Set.toUnfoldable ds)
        visited' = foldl (flip Set.insert) visited deps
      go visited' (tail <> deps)

loadModulePhp
  :: String
  -> Boolean
  -> Map ModuleName String
  -> Map ModuleName String
  -> ModuleName
  -> Effect (Maybe String)
loadModulePhp outputDir emitModules modularMap bundleMap modName =
  case Map.lookup modName modularMap of
    Just code -> pure (Just code)
    Nothing -> case Map.lookup modName bundleMap of
      Just code -> pure (Just code)
      Nothing ->
        if not emitModules then pure Nothing
        else do
          res <- MuHost.readTextFile (outputDir <> "/" <> unwrap modName <> "/index.php")
          pure (if res.ok then Just res.value else Nothing)
