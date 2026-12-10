-- | Resolve source files, FFI package roots and warning settings from Spago metadata.
module Phpurs.Frontend.SpagoSources
  ( SpagoProject
  , discoverSpagoProject
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Foreign.Object (Object)
import Foreign.Object as Object
import Phpurs.Frontend.MuHost as Host
import Phpurs.Frontend.Path (cleanRelPath, isAbsPath, joinPath, trimTrailingSlash)
import Phpurs.Frontend.SpagoLock
  ( LockFile
  , LockPkg
  , WsPkg
  , collectTransitiveDeps
  , decodeLockFile
  )
import Phpurs.Frontend.SpagoYaml (parseYamlCensorWarnings, parseYamlExtraPaths)

type SpagoOptions =
  { includeTests :: Boolean
  , packageName :: Maybe String
  , workspaceDir :: String
  }

type SpagoProject =
  { files :: Array String
  , packageDirs :: Array String
  , censorWarnings :: Array String
  }

type DepEntry =
  { root :: String
  , glob :: String
  }

-- | Discover Spago sources, package root directories for FFI discovery,
-- | and `package.build.censorProjectWarnings` directly from `spago.yaml` + `spago.lock`.
discoverSpagoProject :: SpagoOptions -> Effect (Either String SpagoProject)
discoverSpagoProject opts = do
  let
    wsDir = trimTrailingSlash opts.workspaceDir
    prefix p =
      if wsDir == "" || wsDir == "." then p
      else if isAbsPath p then p
      else wsDir <> "/" <> p
    yamlPath = prefix "spago.yaml"
    lockPath = prefix "spago.lock"

  yamlRes <- Host.readTextFile yamlPath
  let
    yamlExtraPaths = if yamlRes.ok then parseYamlExtraPaths yamlRes.value else Map.empty
    censorWarnings = if yamlRes.ok then parseYamlCensorWarnings yamlRes.value else []

  lockRes <- Host.readTextFile lockPath
  if not lockRes.ok then
    discoverYamlOnly opts wsDir prefix yamlRes.ok yamlExtraPaths censorWarnings
  else
    discoverFromLock opts wsDir lockPath lockRes.value yamlExtraPaths censorWarnings

discoverYamlOnly
  :: SpagoOptions
  -> String
  -> (String -> String)
  -> Boolean
  -> Map String String
  -> Array String
  -> Effect (Either String SpagoProject)
discoverYamlOnly opts wsDir prefix hasYaml yamlExtraPaths censorWarnings =
  if not hasYaml then
    pure
      ( Left
          ( "phpurs: neither spago.lock nor spago.yaml found in "
              <> (if wsDir == "" then "." else wsDir)
          )
      )
  else do
    let
      extraDirs = map prefix (Array.fromFoldable (Map.values yamlExtraPaths))
      baseGlobs =
        [ prefix "src/**/*.purs" ]
          <> (if opts.includeTests then [ prefix "test/**/*.purs" ] else [])
          <> map (\dir -> joinPath dir "src/**/*.purs") extraDirs
    files <- Host.expandGlobs baseGlobs
    pure (Right { files, packageDirs: [ prefix "." ] <> extraDirs, censorWarnings })

discoverFromLock
  :: SpagoOptions
  -> String
  -> String
  -> String
  -> Map String String
  -> Array String
  -> Effect (Either String SpagoProject)
discoverFromLock opts wsDir lockPath lockText yamlExtraPaths censorWarnings =
  case decodeLockFile lockText of
    Left err -> pure (Left ("phpurs: failed to parse " <> lockPath <> ": " <> err))
    Right lock -> do
      let
        selectedWs = case opts.packageName of
          Just name ->
            case Object.lookup name lock.workspacePackages of
              Just pkg -> [ Tuple name pkg ]
              Nothing -> []
          Nothing ->
            Object.toUnfoldable lock.workspacePackages :: Array (Tuple String WsPkg)
      if Array.null selectedWs then
        pure (Left ("phpurs: no matching workspace package found in " <> lockPath))
      else do
        sources <- discoverPackageSources opts wsDir yamlExtraPaths lock selectedWs
        pure (Right { files: sources.files, packageDirs: sources.packageDirs, censorWarnings })

discoverPackageSources
  :: SpagoOptions
  -> String
  -> Map String String
  -> LockFile
  -> Array (Tuple String WsPkg)
  -> Effect { files :: Array String, packageDirs :: Array String }
discoverPackageSources opts wsDir yamlExtraPaths lock selectedWs = do
  let
    rootDeps =
      Array.concatMap
        ( \(Tuple _ pkg) ->
            pkg.coreDeps <> (if opts.includeTests then pkg.testDeps else [])
        )
        selectedWs
    reachable = collectTransitiveDeps lock.workspacePackages lock.packages rootDeps
    wsRoots = map (\(Tuple _ pkg) -> cleanRelPath wsDir pkg.path) selectedWs
    wsGlobs =
      Array.concatMap
        ( \base ->
            [ joinPath base "src/**/*.purs" ]
              <> (if opts.includeTests then [ joinPath base "test/**/*.purs" ] else [])
        )
        wsRoots
  depEntries <- Array.catMaybes <$> traverse
    (resolveDepEntry wsDir yamlExtraPaths lock.workspacePackages lock.packages)
    (Array.fromFoldable reachable)
  let
    depGlobs = map _.glob depEntries
    depDirs = map _.root depEntries
  files <- Host.expandGlobs (wsGlobs <> depGlobs)
  pure { files, packageDirs: wsRoots <> depDirs }

mkDepEntry :: String -> Maybe DepEntry
mkDepEntry root = Just { root, glob: joinPath root "src/**/*.purs" }

resolveDepEntry
  :: String
  -> Map String String
  -> Object WsPkg
  -> Object LockPkg
  -> String
  -> Effect (Maybe DepEntry)
resolveDepEntry wsDir yamlExtraPaths wsPkgs lockPkgs depName =
  case Object.lookup depName wsPkgs of
    Just pkg -> pure (mkDepEntry (cleanRelPath wsDir pkg.path))
    Nothing -> case Map.lookup depName yamlExtraPaths of
      Just localPath -> pure (mkDepEntry (cleanRelPath wsDir localPath))
      Nothing -> case Object.lookup depName lockPkgs of
        Nothing -> pure Nothing
        Just lp -> resolveLockDep wsDir depName lp

resolveLockDep :: String -> String -> LockPkg -> Effect (Maybe DepEntry)
resolveLockDep wsDir depName lp = case lp.pkgType of
  "local" -> pure (lp.path >>= \p -> mkDepEntry (cleanRelPath wsDir p))
  "registry" ->
    pure
      ( lp.version >>= \ver -> mkDepEntry
          (cleanRelPath wsDir (".spago/p/" <> depName <> "-" <> ver))
      )
  "git" -> case lp.rev of
    Nothing -> pure Nothing
    Just rev -> resolveGitDep wsDir depName rev lp.subdir
  _ -> pure Nothing

resolveGitDep :: String -> String -> String -> Maybe String -> Effect (Maybe DepEntry)
resolveGitDep wsDir depName rev mbSubdir = do
  let
    withSubdir base = case mbSubdir of
      Just s | s /= "" -> joinPath base s
      _ -> base
    root1 = withSubdir (cleanRelPath wsDir (".spago/p/" <> depName <> "/" <> rev))
    root2 = withSubdir (cleanRelPath wsDir (".spago/p/" <> depName <> "-" <> rev))
  ex1 <- Host.fileExists (joinPath root1 "src")
  if ex1 then pure (mkDepEntry root1)
  else do
    ex2 <- Host.fileExists (joinPath root2 "src")
    pure (mkDepEntry (if ex2 then root2 else root1))
