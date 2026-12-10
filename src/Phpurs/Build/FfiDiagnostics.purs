-- | Compile-time diagnostics for missing PHP FFI files and idiomatic exports.
module Phpurs.Build.FfiDiagnostics
  ( FfiWarning
  , checkForeignCaptures
  , readProjectCensorCodes
  , reportWarnings
  , spagoPackageName
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl, for_)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error)
import Phpurs.Build.CacheKey (ForeignInput(..))
import Phpurs.Build.Inputs (ForeignCapture)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Foreign.IdiomaticTypes (MatchedDecl(..), matchDecl)
import Phpurs.Foreign.PhpScan (tryParseIdiomaticPhp)
import Phpurs.Frontend.MuHost as MuHost
import Phpurs.Frontend.Path as Path
import Phpurs.Frontend.SpagoYaml (parseYamlCensorWarnings)
import PureScript.Backend.Optimizer.CoreFn (Ann, Ident(..), Module(..))

type FfiWarning =
  { code :: String
  , message :: String
  }

type CaptureEntry =
  { core :: Module Ann
  , ffi :: ForeignCapture
  }

data MissingKind
  = SpagoJsPackage String String
  | LocalWarning FfiWarning
  | NoWarning

maxListedNames :: Int
maxListedNames = 6

formatNameList :: Array String -> String
formatNameList names =
  let
    shown = Array.take maxListedNames names
    extra = Array.length names - Array.length shown
    base = String.joinWith ", " shown
  in
    if extra > 0 then base <> ", +" <> show extra <> " more"
    else base

startsWithDigit :: String -> Boolean
startsWithDigit s =
  let
    c = String.take 1 s
  in
    c >= "0" && c <= "9"

stripPackageVersion :: String -> String
stripPackageVersion raw =
  let
    parts = String.split (Pattern "-") raw
    kept = Array.takeWhile (\seg -> not (startsWithDigit seg)) parts
  in
    if Array.null kept then raw
    else String.joinWith "-" kept

-- | Extract the Spago package name from a `.spago/p/<pkg>-<ver>/...` or
-- | `.spago/<pkg>/...` module path.
spagoPackageName :: String -> Maybe String
spagoPackageName rawPath =
  let
    normalized = String.replaceAll (Pattern "\\") (Replacement "/") rawPath
    segs = String.split (Pattern "/") normalized
  in
    case Array.findIndex (_ == ".spago") segs of
      Nothing -> Nothing
      Just idx -> case Array.index segs (idx + 1) of
        Just "p" -> map stripPackageVersion (Array.index segs (idx + 2))
        Just dir | dir /= "" -> Just (stripPackageVersion dir)
        _ -> Nothing

inspectMissingFile :: CaptureEntry -> Effect MissingKind
inspectMissingFile { core: Module m } =
  case String.stripSuffix (Pattern ".purs") m.path of
    Nothing -> pure NoWarning
    Just base -> do
      let
        modName = unwrap m.name
        jsPath = base <> ".js"
        phpPath = base <> ".php"
        foreignNames = map (\(Ident s) -> s) (Array.fromFoldable (Map.keys m.foreign))
      hasJs <- MuHost.fileExists jsPath
      if hasJs then
        case spagoPackageName m.path of
          Just pkg -> pure (SpagoJsPackage pkg modName)
          Nothing -> pure $ LocalWarning
            { code: "MissingPhpFfiModule"
            , message: modName <> " declares foreign imports (" <> formatNameList foreignNames
                <> ") with JavaScript FFI at "
                <> jsPath
                <> " but no PHP FFI file. Add "
                <> phpPath
                <> " beside "
                <> m.path
                <> "."
            }
      else do
        hasPurs <- MuHost.fileExists m.path
        if hasPurs then
          pure $ LocalWarning
            { code: "MissingPhpFfiModule"
            , message: modName <> " declares foreign imports (" <> formatNameList foreignNames
                <> ") but "
                <> phpPath
                <> " was not found."
            }
        else pure NoWarning

inspectSourceExports :: String -> CaptureEntry -> Effect (Array FfiWarning)
inspectSourceExports file { core: Module m, ffi } = do
  let
    modName = unwrap m.name
    foreignNames = map (\(Ident s) -> s) (Array.fromFoldable (Map.keys m.foreign))
  if String.trim ffi.source == "" then do
    hasPurs <- MuHost.fileExists m.path
    pure $
      if hasPurs then
        [ { code: "MissingPhpFfiModule"
          , message: modName <> " declares foreign imports (" <> formatNameList foreignNames
              <> ") but "
              <> file
              <> " is empty."
          }
        ]
      else []
  else case tryParseIdiomaticPhp ffi.source of
    Nothing -> pure []
    Just parsed -> do
      let
        isMissing ident = case matchDecl parsed ident of
          MatchMissing -> true
          _ -> false
        missing = Array.filter isMissing foreignNames
        available = Array.nub (map _.exportName parsed.functions <> map _.exportName parsed.consts)
        foundSummary =
          if Array.null available then "no top-level PHP functions or constants found"
          else "found: " <> formatNameList available
      pure $ map
        ( \ident ->
            { code: "MissingPhpFfiExport"
            , message: modName <> "." <> ident
                <> " is declared as a foreign import but not found in "
                <> file
                <> " ("
                <> foundSummary
                <> ")."
            }
        )
        missing

inspectCapture
  :: CaptureEntry -> Effect { pkgMods :: Array (Tuple String String), warnings :: Array FfiWarning }
inspectCapture entry@{ core: Module m, ffi }
  | Map.isEmpty m.foreign = pure { pkgMods: [], warnings: [] }
  | otherwise = case ffi.input of
      NoForeign -> pure { pkgMods: [], warnings: [] }
      MissingForeign -> do
        kind <- inspectMissingFile entry
        pure case kind of
          SpagoJsPackage pkg modName -> { pkgMods: [ Tuple pkg modName ], warnings: [] }
          LocalWarning w -> { pkgMods: [], warnings: [ w ] }
          NoWarning -> { pkgMods: [], warnings: [] }
      ForeignSource file _ -> do
        warnings <- inspectSourceExports file entry
        pure { pkgMods: [], warnings }

groupPackageWarnings :: Array (Tuple String String) -> Array FfiWarning
groupPackageWarnings pairs =
  let
    grouped :: Map String (Array String)
    grouped = foldl
      ( \acc (Tuple pkg modName) -> Map.alter
          (\prev -> Just (Array.snoc (fromMaybe [] prev) modName))
          pkg
          acc
      )
      Map.empty
      pairs
    toWarning (Tuple pkg mods) =
      let
        uniqueMods = Array.nub mods
      in
        { code: "MissingPhpFfiModule"
        , message: "package '" <> pkg <> "' uses JavaScript FFI (" <> formatNameList uniqueMods
            <> ") with no PHP FFI files.\n  Hint: add its PHP port (e.g. phpurs-"
            <> pkg
            <> ") under workspace.extraPackages in spago.yaml."
        }
  in
    map toWarning (Map.toUnfoldable grouped :: Array _)

checkForeignCaptures :: Array CaptureEntry -> Effect (Array FfiWarning)
checkForeignCaptures captures = do
  jobs <- Parallel.defaultJobs
  results <- Parallel.parMapEffect jobs inspectCapture captures
  let
    pkgWarnings = groupPackageWarnings (Array.concatMap _.pkgMods results)
    localWarnings = Array.concatMap _.warnings results
  pure (pkgWarnings <> localWarnings)

-- | Read `package.build.censorProjectWarnings` from `spago.yaml` when present.
readProjectCensorCodes :: String -> Effect (Array String)
readProjectCensorCodes dir = do
  res <- MuHost.readTextFile (Path.joinPath dir "spago.yaml")
  pure if res.ok then parseYamlCensorWarnings res.value else []

formatWarning :: FfiWarning -> String
formatWarning w = "[phpurs] warning [" <> w.code <> "]: " <> w.message

reportWarnings
  :: { quiet :: Boolean, strictWarnings :: Boolean, censorCodes :: Array String }
  -> Array FfiWarning
  -> Aff Unit
reportWarnings opts warnings = do
  let
    censorSet = Set.fromFoldable opts.censorCodes
    active =
      if Set.member "all" censorSet then []
      else Array.filter (\w -> not (Set.member w.code censorSet)) warnings
  when (not opts.quiet)
    $ liftEffect
    $ for_ active \w -> Console.error (formatWarning w)
  when (opts.strictWarnings && not (Array.null active))
    $ throwError
    $ error
        ( "phpurs failed under --strict with " <> show (Array.length active) <>
            " FFI warning(s)"
        )
