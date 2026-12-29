-- | Final PHP output emission: entrypoints, bundles, runtime, and
-- | bounded cleanup of obsolete owned files.
module Main.Outputs (Config, finalize) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl, for_)
import Data.List (List(..))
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
import Phpurs.Build.Parallel as Parallel
import Phpurs.Build.Profile as Profile
import Phpurs.Frontend.MuHost as MuHost
import Phpurs.Printer.EntryPoint (printBundleFile, printModularEntryPoint)
import Phpurs.Printer.File (stripRequireHeader)
import Phpurs.Printer.ModuleScan (ModuleScanIndex, buildModuleScanIndex, scanReferencedModules)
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
    modNames = map (\(Module m) -> m.name) finalModulesArray
    knownSet = Set.fromFoldable modNames
    root = ModuleName mainMod
    coreFnReachable = Selection.reachableFrom coreFnClosure [ root ]
  if not (Set.member root knownSet) then
    pure coreFnReachable
  else do
    let
      candidates = Array.filter (\m -> Set.member m coreFnReachable) modNames
      scanIndex = buildModuleScanIndex (map unwrap modNames)
    phpCache <- preloadModulePhp config.outputDir config.emission.emitModules modularMap bundleMap
      candidates
    let
      eagerMissing = Array.filter (isMissingFfi phpCache root) candidates
      roots = Array.cons root eagerMissing
    bfsRuntime config.outputDir config.emission.emitModules phpCache coreFnClosure scanIndex
      (Set.fromFoldable roots)
      (List.fromFoldable roots)
      Nil

isMissingFfi :: Map ModuleName (Maybe String) -> ModuleName -> ModuleName -> Boolean
isMissingFfi phpCache root modName =
  modName /= root && case Map.lookup modName phpCache of
    Just (Just code) -> String.contains (Pattern "Missing PHP FFI export:") code
    _ -> false

preloadModulePhp
  :: String
  -> Boolean
  -> Map ModuleName String
  -> Map ModuleName String
  -> Array ModuleName
  -> Effect (Map ModuleName (Maybe String))
preloadModulePhp outputDir emitModules modularMap bundleMap candidates = do
  let
    inMem = Array.mapMaybe checkMem candidates
    inMemMap = Map.fromFoldable inMem
    needDisk =
      if not emitModules then []
      else Array.filter (\m -> not (Map.member m inMemMap)) candidates
  diskPairs <-
    if Array.null needDisk then pure []
    else if Array.length needDisk < 4 then traverse readOne needDisk
    else do
      jobs <- Parallel.defaultJobs
      Parallel.parMapEffect (min (max 1 jobs) (Array.length needDisk)) readOne needDisk
  pure (Map.union inMemMap (Map.fromFoldable diskPairs))
  where
  checkMem modName = case Map.lookup modName modularMap of
    Just code -> Just (Tuple modName (Just code))
    Nothing -> case Map.lookup modName bundleMap of
      Just code -> Just (Tuple modName (Just code))
      Nothing -> Nothing

  readOne modName = do
    res <- MuHost.readTextFile (outputDir <> "/" <> unwrap modName <> "/index.php")
    pure (Tuple modName (if res.ok then Just res.value else Nothing))

bfsRuntime
  :: String
  -> Boolean
  -> Map ModuleName (Maybe String)
  -> Map ModuleName (Set ModuleName)
  -> ModuleScanIndex
  -> Set ModuleName
  -> List ModuleName
  -> List ModuleName
  -> Effect (Set ModuleName)
bfsRuntime outputDir emitModules phpCache coreFnClosure scanIndex = go
  where
  go visited Nil Nil = pure visited
  go visited Nil back = go visited (List.reverse back) Nil
  go visited (Cons cur tail) back = do
    mbCode <- case Map.lookup cur phpCache of
      Just cached -> pure cached
      Nothing -> readModuleFromDisk outputDir emitModules cur
    let
      deps = case mbCode of
        Just code ->
          let
            refs = scanReferencedModules scanIndex (stripRequireHeader code)
          in
            Array.mapMaybe
              ( \nm ->
                  let
                    mn = ModuleName nm
                  in
                    if mn /= cur && not (Set.member mn visited) then Just mn
                    else Nothing
              )
              (Array.fromFoldable refs)
        Nothing ->
          case Map.lookup cur coreFnClosure of
            Nothing -> []
            Just ds -> Array.filter (\d -> not (Set.member d visited)) (Set.toUnfoldable ds)
      visited' = foldl (flip Set.insert) visited deps
      back' = foldl (flip Cons) back deps
    go visited' tail back'

readModuleFromDisk :: String -> Boolean -> ModuleName -> Effect (Maybe String)
readModuleFromDisk outputDir emitModules modName =
  if not emitModules then pure Nothing
  else do
    res <- MuHost.readTextFile (outputDir <> "/" <> unwrap modName <> "/index.php")
    pure (if res.ok then Just res.value else Nothing)
