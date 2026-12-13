-- | Compile-time Composer diagnostics: missing vendor/autoload.php, missing
-- | third-party package requirements, and unguarded external PHP namespaces in
-- | FFI files not covered by `vendor/composer/installed.json`.
module Phpurs.Build.ComposerDiagnostics
  ( ComposerCheckInput
  , checkComposerDiagnostics
  ) where

import Prelude

import Data.Argonaut.Core (Json, toArray, toObject, toString)
import Data.Argonaut.Parser (jsonParser)
import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Foreign.Object as Object
import Phpurs.Build.CacheKey (ForeignInput(..))
import Phpurs.Build.FfiDiagnostics (FfiWarning)
import Phpurs.Build.Inputs (ForeignCapture)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Foreign.PhpScan (extractExternalNamespaces)
import Phpurs.Frontend.MuHost.Fs as MuFs
import Phpurs.Frontend.Path as Path
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..))

type ComposerCheckInput =
  { cwd :: String
  , autoloadPath :: Maybe String
  , packageRoots :: Array String
  , allModules :: Array (Module Ann)
  , captures :: Array { core :: Module Ann, ffi :: ForeignCapture }
  }

type InstalledComposer =
  { hasAutoload :: Boolean
  , autoloadDisplay :: String
  , vendorDir :: String
  , installedJsonLoaded :: Boolean
  , packages :: Set String
  , prefixes :: Array String
  }

maxListed :: Int
maxListed = 6

formatList :: Array String -> String
formatList xs =
  let
    shown = Array.take maxListed xs
    extra = Array.length xs - Array.length shown
    base = String.joinWith ", " shown
  in
    if extra > 0 then base <> ", +" <> show extra <> " more" else base

isPlatformRequirement :: String -> Boolean
isPlatformRequirement raw =
  let
    k = String.toLower raw
  in
    k == "php"
      || k == "hhvm"
      || k == "phpurs/lib-deps"
      || isJust (String.stripPrefix (Pattern "php-") k)
      || isJust (String.stripPrefix (Pattern "ext-") k)
      || isJust (String.stripPrefix (Pattern "lib-") k)
      || isJust (String.stripPrefix (Pattern "composer-") k)
  where
  isJust (Just _) = true
  isJust Nothing = false

extractRequireNames :: Json -> Array String
extractRequireNames json = fromMaybe [] do
  obj <- toObject json
  req <- Object.lookup "require" obj >>= toObject
  pure $ Array.filter (not <<< isPlatformRequirement) (Object.keys req)

normalizePrefix :: String -> String
normalizePrefix raw =
  let
    lower = String.toLower (fromMaybe raw (String.stripPrefix (Pattern "\\") raw))
  in
    if lower == "" then ""
    else if SCU.takeRight 1 lower == "\\" then lower
    else lower <> "\\"

extractAutoloadPrefixes :: Json -> Array String
extractAutoloadPrefixes json = fromMaybe [] do
  obj <- toObject json
  auto <- Object.lookup "autoload" obj >>= toObject
  let
    fromKey k = fromMaybe [] do
      section <- Object.lookup k auto >>= toObject
      pure $ map normalizePrefix (Object.keys section)
  pure (fromKey "psr-4" <> fromKey "psr-0")

extractPackageEntry :: Json -> { names :: Array String, prefixes :: Array String }
extractPackageEntry json = fromMaybe { names: [], prefixes: [] } do
  obj <- toObject json
  let
    own = case Object.lookup "name" obj >>= toString of
      Just n -> [ String.toLower n ]
      Nothing -> []
    extraKeys k = case Object.lookup k obj >>= toObject of
      Just m -> map String.toLower (Object.keys m)
      Nothing -> []
  pure
    { names: own <> extraKeys "replace" <> extraKeys "provide"
    , prefixes: extractAutoloadPrefixes json
    }

parseInstalledJson :: String -> Maybe { packages :: Set String, prefixes :: Array String }
parseInstalledJson raw = case jsonParser raw of
  Left _ -> Nothing
  Right json -> do
    entries <- case toArray json of
      Just arr -> Just arr
      Nothing -> toObject json >>= Object.lookup "packages" >>= toArray
    let
      parsed = map extractPackageEntry entries
      pkgs = Set.fromFoldable (Array.concatMap _.names parsed)
      prefs = Array.nub (Array.concatMap _.prefixes parsed)
    pure { packages: pkgs, prefixes: prefs }

parentDir :: String -> String
parentDir p =
  let
    clean = Path.trimTrailingSlash (String.replaceAll (Pattern "\\") (Replacement "/") p)
  in
    case String.lastIndexOf (Pattern "/") clean of
      Nothing -> "."
      Just 0 -> "/"
      Just idx -> SCU.take idx clean

loadComposerState :: String -> Maybe String -> Effect (Tuple (Maybe Json) InstalledComposer)
loadComposerState cwd mbAutoload = do
  let
    autoloadDisplay = fromMaybe "vendor/autoload.php" mbAutoload
    autoloadAbs =
      if Path.isAbsPath autoloadDisplay then autoloadDisplay
      else Path.joinPath cwd autoloadDisplay
    vendorDir = parentDir autoloadAbs
  hasAutoload <- MuFs.fileExists autoloadAbs
  rootRes <- MuFs.readTextFile (Path.joinPath cwd "composer.json")
  let
    rootJson =
      if rootRes.ok then case jsonParser rootRes.value of
        Right j -> Just j
        Left _ -> Nothing
      else Nothing
    rootPrefixes = maybe [] extractAutoloadPrefixes rootJson
  installed <-
    if hasAutoload then do
      res <- MuFs.readTextFile (Path.joinPath vendorDir "composer/installed.json")
      pure $ if res.ok then parseInstalledJson res.value else Nothing
    else pure Nothing
  let
    state = case installed of
      Just inst ->
        { hasAutoload
        , autoloadDisplay
        , vendorDir
        , installedJsonLoaded: true
        , packages: inst.packages
        , prefixes: Array.nub (rootPrefixes <> inst.prefixes)
        }
      Nothing ->
        { hasAutoload
        , autoloadDisplay
        , vendorDir
        , installedJsonLoaded: false
        , packages: Set.empty
        , prefixes: rootPrefixes
        }
  pure (Tuple rootJson state)
  where
  maybe d f = case _ of
    Nothing -> d
    Just x -> f x

checkRootComposer :: Maybe Json -> InstalledComposer -> Array FfiWarning
checkRootComposer mbRootJson state = case mbRootJson of
  Nothing -> []
  Just json ->
    let
      reqs = extractRequireNames json
    in
      if Array.null reqs || state.hasAutoload then []
      else
        [ { code: "MissingComposerAutoload"
          , message: "composer.json requires " <> formatList reqs
              <> " but "
              <> state.autoloadDisplay
              <>
                " was not found.\n  Hint: run `composer install` (or pass `--autoload-path <path>`)."
          }
        ]

checkExternalPackageManifests
  :: String -> Array String -> InstalledComposer -> Effect (Array FfiWarning)
checkExternalPackageManifests cwd packageRoots state = do
  let
    normCwd = Path.trimTrailingSlash cwd
    otherRoots = Array.filter (\r -> Path.trimTrailingSlash r /= normCwd) packageRoots
    manifestPaths = map (\r -> Path.joinPath r "composer.json") otherRoots
  if Array.null manifestPaths then pure []
  else do
    stats <- MuFs.statFilesPar manifestPaths
    let existing = Array.mapMaybe (\s -> if s.exists then Just s.path else Nothing) stats
    if Array.null existing then pure []
    else do
      files <- MuFs.readTextFilesPar existing
      pure $ Array.concatMap inspectManifest files
  where
  inspectManifest item
    | not item.ok = []
    | otherwise = case jsonParser item.value of
        Left _ -> []
        Right json ->
          let
            reqs = extractRequireNames json
            missing =
              if not state.hasAutoload then reqs
              else if not state.installedJsonLoaded then []
              else Array.filter (\p -> not (Set.member (String.toLower p) state.packages)) reqs
          in
            if Array.null missing then []
            else
              [ { code: "MissingComposerPackage"
                , message: item.path <> " requires Composer package(s) " <> formatList missing
                    <> " not installed in "
                    <> state.vendorDir
                    <> ".\n  Hint: run `composer require "
                    <> String.joinWith " " missing
                    <> "`."
                }
              ]

isCoveredByPrefix :: Array String -> String -> Boolean
isCoveredByPrefix prefixes fqn = Array.any matches prefixes
  where
  lower = String.toLower fqn

  matches pref
    | pref == "" = true
    | otherwise =
        let
          exact = fromMaybe pref (String.stripSuffix (Pattern "\\") pref)
        in
          lower == exact || case String.stripPrefix (Pattern pref) lower of
            Just _ -> true
            Nothing -> false

isCompiledModuleNamespace :: Set String -> String -> Boolean
isCompiledModuleNamespace modNamespaces fqn =
  let
    lower = String.toLower fqn
    segs = String.split (Pattern "\\") lower
    parent =
      if Array.length segs >= 2 then String.joinWith "\\" (Array.dropEnd 1 segs) else ""
  in
    Set.member lower modNamespaces || (parent /= "" && Set.member parent modNamespaces)

isAmpOrRevolt :: String -> Boolean
isAmpOrRevolt fqn =
  let
    lower = String.toLower fqn
  in
    isJust (String.stripPrefix (Pattern "amp\\") lower)
      || isJust (String.stripPrefix (Pattern "revolt\\") lower)
  where
  isJust (Just _) = true
  isJust Nothing = false

checkFfiNamespaces
  :: Array (Module Ann)
  -> InstalledComposer
  -> Array { core :: Module Ann, ffi :: ForeignCapture }
  -> Effect (Array FfiWarning)
checkFfiNamespaces allModules state captures =
  if state.hasAutoload && not state.installedJsonLoaded then pure []
  else do
    let
      candidates = Array.mapMaybe extractCandidate captures
    if Array.null candidates then pure []
    else do
      jobs <- Parallel.defaultJobs
      scanned <- Parallel.parMapEffect jobs
        ( \c -> pure
            { modName: c.modName, file: c.file, rawRefs: extractExternalNamespaces c.source }
        )
        candidates
      let nonEmpty = Array.filter (\s -> not (Array.null s.rawRefs)) scanned
      if Array.null nonEmpty then pure []
      else do
        let modNamespaces = collectModuleNamespaces allModules
        pure $ Array.concatMap (buildNamespaceWarning state modNamespaces) nonEmpty
  where
  extractCandidate { core: Module m, ffi } = case ffi.input of
    ForeignSource file _ | String.contains (Pattern "\\") ffi.source ->
      Just { modName: unwrap m.name, file, source: ffi.source }
    _ -> Nothing

collectModuleNamespaces :: Array (Module Ann) -> Set String
collectModuleNamespaces = foldl
  ( \acc (Module m) ->
      Set.insert
        (String.toLower (String.replaceAll (Pattern ".") (Replacement "\\") (unwrap m.name)))
        acc
  )
  Set.empty

buildNamespaceWarning
  :: InstalledComposer
  -> Set String
  -> { modName :: String, file :: String, rawRefs :: Array String }
  -> Array FfiWarning
buildNamespaceWarning state modNamespaces { modName, file, rawRefs } =
  let
    externalRefs = Array.filter (not <<< isCompiledModuleNamespace modNamespaces) rawRefs
    missing =
      if not state.hasAutoload then externalRefs
      else Array.filter (not <<< isCoveredByPrefix state.prefixes) externalRefs
  in
    if Array.null missing then []
    else
      let
        ampHint =
          if Array.any isAmpOrRevolt missing then
            " (for Amp/Revolt, install e.g. `composer require amphp/amp revolt/event-loop`)"
          else ""
        hint =
          if not state.hasAutoload then
            "\n  Hint: run `composer install` (or `composer require ...` if not yet listed in composer.json)"
              <> ampHint
              <> "."
          else
            "\n  Hint: install the missing package with `composer require`" <> ampHint <> "."
        whereDesc =
          if not state.hasAutoload then
            "but " <> state.autoloadDisplay <> " was not found."
          else
            "not found in " <> state.vendorDir <> "/composer/installed.json."
      in
        [ { code: "MissingComposerDependency"
          , message: modName <> " (" <> file <> ") references external PHP symbol(s) ("
              <> formatList missing
              <> "), "
              <> whereDesc
              <> hint
          }
        ]

-- | Run compile-time Composer checks against the root manifest, third-party
-- | package manifests, and unguarded external PHP namespaces in FFI files.
checkComposerDiagnostics :: ComposerCheckInput -> Effect (Array FfiWarning)
checkComposerDiagnostics input = do
  Tuple rootJson state <- loadComposerState input.cwd input.autoloadPath
  pkgWarnings <- checkExternalPackageManifests input.cwd input.packageRoots state
  ffiWarnings <- checkFfiNamespaces input.allModules state input.captures
  let rootWarnings = checkRootComposer rootJson state
  pure (rootWarnings <> pkgWarnings <> ffiWarnings)
