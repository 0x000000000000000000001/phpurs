-- | Discover, compile and restore typed source modules for the PHP backend.
module Phpurs.Frontend.Compile
  ( runMuFrontend
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl, for_)
import Data.List (List(..))
import Data.List as List
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Effect.Aff (Aff, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error)
import Mu.Api as Mu
import Phpurs.Frontend.MuBridge (muModuleToCoreFn)
import Phpurs.Frontend.MuHost as Host
import Phpurs.Frontend.Path (dedupPreserve)
import Phpurs.Frontend.SpagoSources (SpagoProject, discoverSpagoProject)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module)
import PureScript.Backend.Optimizer.CoreFn.Sort (sortModules)

type FrontendConfig =
  { workspaceDir :: String
  , spagoMode :: Boolean
  , spagoTest :: Boolean
  , spagoPackage :: Maybe String
  , sources :: Array String
  , outputDir :: String
  , emitTcorefn :: Boolean
  , forceBuild :: Boolean
  , jsonErrors :: Boolean
  , censorCodes :: Array String
  , strictWarnings :: Boolean
  , mainModule :: Maybe String
  , pruneToMain :: Boolean
  , quiet :: Boolean
  , verbose :: Boolean
  }

type FrontendResult =
  { modules :: List (Module Ann)
  , moduleEntries :: Array Mu.ModuleManifestEntry
  }

-- | Run the embedded `mu` typed frontend directly in memory and return topologically
-- | sorted PBO `Module Ann` values with zero `corefn.json` I/O on the hot path.
runMuFrontend :: FrontendConfig -> Aff FrontendResult
runMuFrontend config = do
  project <- discoverSources config
  let muOpts = compileOptions config
  res <- compileSources config muOpts project
  let
    targetEntries = selectModuleEntries config res.moduleEntries
    targetSet = Set.fromFoldable (map _.name targetEntries)
    targetOrderedKeys = Array.filter (\k -> Set.member k targetSet) res.orderedKeys
    targetCompiled = Array.filter (\m -> Set.member m.modKey targetSet) res.compiled
    compiledMap = mergeConvertedModules Map.empty targetCompiled
    missingKeys = Array.filter (\k -> not (Map.member k compiledMap)) targetOrderedKeys
  fullMap <- materializeModules muOpts missingKeys compiledMap
  when (not config.quiet && config.verbose) do
    let
      compiledCount = Map.size compiledMap
      cachedCount = Array.length missingKeys
      totalCount = Array.length targetOrderedKeys
    liftEffect $ Console.error
      ( "[phpurs] mu: " <> show compiledCount <> " compiled, " <> show cachedCount
          <> " cached ("
          <> show totalCount
          <> " total)"
          <> (if config.emitTcorefn then " [+tcorefn]" else " [in-memory]")
      )
  let orderedMods = Array.mapMaybe (\k -> Map.lookup k fullMap) targetOrderedKeys
  pure
    { modules: sortModules (List.fromFoldable orderedMods)
    , moduleEntries: targetEntries
    }

discoverSources :: FrontendConfig -> Aff SpagoProject
discoverSources config = do
  project <-
    if config.spagoMode then do
      res <- liftEffect
        ( discoverSpagoProject
            { includeTests: config.spagoTest
            , packageName: config.spagoPackage
            , workspaceDir: config.workspaceDir
            }
        )
      case res of
        Left err -> throwError (error err)
        Right proj -> pure proj
    else pure { files: [], packageDirs: [], censorWarnings: [] }
  explicitFiles <-
    if Array.null config.sources then pure []
    else liftEffect (Host.expandGlobs config.sources)
  let allFiles = dedupPreserve (project.files <> explicitFiles)
  when (Array.null allFiles) $
    throwError (error "phpurs: no PureScript source files found for --spago/--sources")
  pure (project { files = allFiles })

compileOptions :: FrontendConfig -> Mu.CompileOptions
compileOptions config =
  let
    prePruneFilter = case config.mainModule of
      Just mainMod | config.pruneToMain && mainMod /= "" ->
        Just
          { scopeKey: mainMod
          , select: \nodes -> pure (reachableNames mainMod nodes)
          }
      _ -> Nothing
  in
    (Mu.defaultCompileOptions config.outputDir)
      { cacheDir = Just (config.outputDir <> "/.mu-cache")
      , emitCoreFnJson = config.emitTcorefn
      , quiet = true
      , expandGlobs = false
      , forceAll = config.forceBuild
      , pruneFilter = prePruneFilter
      }

compileSources :: FrontendConfig -> Mu.CompileOptions -> SpagoProject -> Aff Mu.CompileResult
compileSources config muOpts project = do
  muRes <- liftEffect (Mu.compileFilesWithHost Host.muHost muOpts project.files)
  case muRes of
    Left diags -> do
      liftEffect do
        if config.jsonErrors then
          Host.printLine (Mu.diagnosticsToPursJson [] diags)
        else
          for_ diags \d -> Host.printErrLine (Mu.formatDiagnosticText d)
      throwError (error ("mu frontend failed with " <> show (Array.length diags) <> " error(s)"))
    Right res -> do
      let
        censorSet = Set.fromFoldable (config.censorCodes <> project.censorWarnings)
        filteredWarnings =
          if Set.member "all" censorSet then []
          else Array.filter (\w -> not (Set.member w.code censorSet)) res.warnings
      liftEffect do
        -- Matches `purs --json-errors`: always emit a valid JSON payload on stdout.
        if config.jsonErrors then
          Host.printLine (Mu.diagnosticsToPursJson filteredWarnings [])
        else
          for_ filteredWarnings \w -> Host.printErrLine (Mu.formatDiagnosticText w)
      when (config.strictWarnings && not (Array.null filteredWarnings)) $
        throwError
          ( error
              ( "mu frontend failed under --strict with " <> show (Array.length filteredWarnings) <>
                  " warning(s)"
              )
          )
      pure res

selectModuleEntries
  :: FrontendConfig -> Array Mu.ModuleManifestEntry -> Array Mu.ModuleManifestEntry
selectModuleEntries config entries = case config.mainModule of
  Just mainMod | config.pruneToMain && mainMod /= "" ->
    let
      keep = reachableFromEntries mainMod entries
    in
      Array.filter (\e -> Set.member e.name keep) entries
  _ -> entries

mergeConvertedModules
  :: Map String (Module Ann) -> Array Mu.CompiledModuleMem -> Map String (Module Ann)
mergeConvertedModules initial modules =
  let
    pairs = Host.parMap (\m -> Tuple m.modKey (muModuleToCoreFn m.coreModule)) modules
  in
    foldl (\acc (Tuple key value) -> Map.insert key value acc) initial pairs

materializeModules
  :: Mu.CompileOptions
  -> Array String
  -> Map String (Module Ann)
  -> Aff (Map String (Module Ann))
materializeModules muOpts missingKeys compiledMap =
  if Array.null missingKeys then pure compiledMap
  else do
    eSess <- liftEffect (Mu.openCacheSessionWithHost Host.muHost muOpts)
    case eSess of
      Left err -> throwError (error err)
      Right sess -> do
        matRes <- liftEffect
          (Mu.materializeFromSessionWithHost Host.muHost sess missingKeys Map.empty)
        case matRes of
          Left errs -> throwError
            ( error
                ( "mu cache materialization failed: " <> show (Array.length errs) <>
                    " error(s)"
                )
            )
          Right res -> pure (mergeConvertedModules compiledMap res.modules)

reachableNames
  :: String -> Array { name :: String, path :: String, depsCsv :: String } -> Set String
reachableNames root nodes =
  reachableFromDepMap root
    ( foldl
        ( \acc n ->
            Map.insert n.name (Array.filter (_ /= "") (String.split (Pattern ",") n.depsCsv)) acc
        )
        Map.empty
        nodes
    )

reachableFromEntries :: String -> Array Mu.ModuleManifestEntry -> Set String
reachableFromEntries root entries =
  reachableFromDepMap root (foldl (\acc e -> Map.insert e.name e.deps acc) Map.empty entries)

reachableFromDepMap :: String -> Map String (Array String) -> Set String
reachableFromDepMap root depMap =
  if not (Map.member root depMap) then
    Map.keys depMap
  else
    collectReachable depMap Set.empty (List.singleton root)

collectReachable :: Map String (Array String) -> Set String -> List String -> Set String
collectReachable depMap = go
  where
  go :: Set String -> List String -> Set String
  go visited = case _ of
    Nil -> visited
    Cons cur rest ->
      if Set.member cur visited then go visited rest
      else
        let
          visited' = Set.insert cur visited
          next = case Map.lookup cur depMap of
            Nothing -> rest
            Just ds -> foldl (\q d -> if Set.member d visited' then q else Cons d q) rest ds
        in
          go visited' next
