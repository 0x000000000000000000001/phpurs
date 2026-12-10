-- | Explicit foreground `--watch` mode (zero background daemon).
module Main.Watch (runWatch) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Maybe (Maybe(..), isJust)
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Effect.Aff (Aff, attempt)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (message)
import Main.Options (Options)
import Phpurs.Budget (watchPollIntervalMs)
import Phpurs.Build.Watch (waitForSourceChange)
import Phpurs.Frontend.MuHost as Host
import Phpurs.Frontend.Path (dedupPreserve, joinPath, trimTrailingSlash)
import Phpurs.Frontend.SpagoSources (discoverSpagoProject)

-- | Run an initial build, then watch PureScript sources, PHP FFI files, and
-- | manifests until `SIGINT`/`SIGTERM` stops the process cleanly.
runWatch :: Options -> Aff Unit -> Aff Unit
runWatch options runBuild = do
  runOnce
  loop
  where
  logMsg msg = when (not options.quiet) $ liftEffect (Console.error msg)

  runOnce = do
    outcome <- attempt runBuild
    case outcome of
      Right _ -> pure unit
      Left err -> liftEffect $ Console.error ("[phpurs] --watch build error: " <> message err)

  loop = do
    files <- discoverWatchedFiles options
    let
      dirs = watchedSourceDirs options.outputDir files
      targets = dedupPreserve (files <> dirs)
    logMsg
      ( "[phpurs] --watch: watching " <> show (Array.length files) <>
          " file(s) (Ctrl+C to stop)"
      )
    changed <- waitForSourceChange targets watchPollIntervalMs
    if not changed then
      logMsg "[phpurs] --watch: stopped cleanly"
    else do
      logMsg "[phpurs] --watch: change detected, rebuilding..."
      runOnce
      loop

discoverWatchedFiles :: Options -> Aff (Array String)
discoverWatchedFiles options = do
  let useSpago = options.spagoMode || Array.null options.sources
  { spagoPurs, spagoPhpGlobs } <- discoverSpagoWatched useSpago options
  manifests <- discoverManifests useSpago
  explicitPurs <-
    if Array.null options.sources then pure []
    else liftEffect (Host.expandGlobs options.sources)
  explicitPhp <- discoverCompanionPhp explicitPurs
  let
    ffiGlobs = case options.args.mbFfiDir of
      Just dir | dir /= "" -> [ joinPath dir "**/*.php" ]
      _ -> []
    allPhpGlobs = dedupPreserve (spagoPhpGlobs <> ffiGlobs)
  discoveredPhp <-
    if Array.null allPhpGlobs then pure []
    else liftEffect (Host.expandGlobs allPhpGlobs)
  let
    allFiles = dedupPreserve
      (spagoPurs <> explicitPurs <> discoveredPhp <> explicitPhp <> manifests)
  if Array.null allFiles then
    liftEffect
      (Host.expandGlobs [ "src/**/*.purs", "test/**/*.purs", "src/**/*.php", "test/**/*.php" ])
  else
    pure allFiles

discoverSpagoWatched
  :: Boolean -> Options -> Aff { spagoPurs :: Array String, spagoPhpGlobs :: Array String }
discoverSpagoWatched false _ = pure { spagoPurs: [], spagoPhpGlobs: [] }
discoverSpagoWatched true options = do
  res <- liftEffect
    ( discoverSpagoProject
        { includeTests: options.spagoTest
        , packageName: options.spagoPackage
        , workspaceDir: "."
        }
    )
  pure case res of
    Right proj ->
      let
        localDirs = Array.filter (not <<< isSpagoCacheDir) proj.packageDirs
        phpGlobs = Array.concatMap
          ( \dir ->
              [ joinPath dir "src/**/*.php" ]
                <> (if options.spagoTest then [ joinPath dir "test/**/*.php" ] else [])
          )
          localDirs
      in
        { spagoPurs: proj.files, spagoPhpGlobs: phpGlobs }
    Left _ ->
      { spagoPurs: []
      , spagoPhpGlobs:
          [ "src/**/*.php" ] <> (if options.spagoTest then [ "test/**/*.php" ] else [])
      }

discoverManifests :: Boolean -> Aff (Array String)
discoverManifests false = pure []
discoverManifests true = liftEffect do
  candidates <- traverse
    (\p -> map (\ex -> if ex then Just p else Nothing) (Host.fileExists p))
    [ "spago.yaml", "spago.lock", "composer.json" ]
  pure (Array.catMaybes candidates)

discoverCompanionPhp :: Array String -> Aff (Array String)
discoverCompanionPhp pursFiles =
  if Array.null pursFiles then pure []
  else liftEffect do
    let candidates = Array.mapMaybe pursToPhpPath pursFiles
    checked <- traverse
      (\p -> map (\ex -> if ex then Just p else Nothing) (Host.fileExists p))
      candidates
    pure (Array.catMaybes checked)

-- | Watch parent directories of local source files so newly created `.purs` or
-- | `.php` files are detected on the next poll tick without watching `.` or output.
watchedSourceDirs :: String -> Array String -> Array String
watchedSourceDirs outputDir files =
  let
    cleanOut = trimTrailingSlash outputDir
    isWatchedDir d =
      d /= "" && d /= "." && d /= "/" && d /= cleanOut
        && not (isSpagoCacheDir d)
        && not (isJust (String.stripPrefix (Pattern (cleanOut <> "/")) d))
  in
    dedupPreserve $ Array.filter isWatchedDir $ Array.mapMaybe parentDir files

parentDir :: String -> Maybe String
parentDir p = case String.lastIndexOf (Pattern "/") p of
  Nothing -> Nothing
  Just idx -> Just (SCU.take idx p)

isSpagoCacheDir :: String -> Boolean
isSpagoCacheDir dir =
  dir == ".spago"
    || String.contains (Pattern ".spago/") dir
    || String.contains (Pattern "/.spago") dir

pursToPhpPath :: String -> Maybe String
pursToPhpPath p =
  let
    suffixLen = 5
  in
    if SCU.takeRight suffixLen p == ".purs" then Just (SCU.dropRight suffixLen p <> ".php")
    else Nothing
