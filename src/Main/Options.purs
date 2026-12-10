-- | Parsed build options shared by the Main orchestration.
module Main.Options
  ( Options
  , parseOptions
  , phpursVersion
  , usageText
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.Build.ModuleState (Emission)
import Phpurs.Build.PurmetaBudget as PurmetaBudget
import Phpurs.Build.RewriteLimit as RewriteLimit
import PureScript.Backend.Optimizer.App (CLIArgs, parseCLIArgs)

type Options =
  { args :: CLIArgs
  , verbose :: Boolean
  , quiet :: Boolean
  , devMode :: Boolean
  , watchMode :: Boolean
  , emission :: Emission
  , outputDir :: String
  , explicitOutputDir :: Boolean
  , profileBuild :: Boolean
  , purmetaBudget :: Maybe Number
  , rewriteLimit :: Int
  , profilePurmeta :: Boolean
  , noCache :: Boolean
  , spagoMode :: Boolean
  , spagoTest :: Boolean
  , spagoPackage :: Maybe String
  , sources :: Array String
  , fromCorefn :: Boolean
  , emitTcorefn :: Boolean
  , forceBuild :: Boolean
  , strictWarnings :: Boolean
  , jsonErrors :: Boolean
  , censorCodes :: Array String
  , showHelp :: Boolean
  }

collectOptionValues :: String -> Array String -> Array String
collectOptionValues flag args = go 0 []
  where
  n = Array.length args
  go i acc
    | i >= n = acc
    | otherwise = case Array.index args i of
        Just a | a == flag ->
          case Array.index args (i + 1) of
            Just v -> go (i + 2) (Array.snoc acc v)
            Nothing -> acc
        Just a -> case String.stripPrefix (Pattern (flag <> "=")) a of
          Just v -> go (i + 1) (Array.snoc acc v)
          Nothing -> go (i + 1) acc
        Nothing -> acc

phpursVersion :: String
phpursVersion = "1.1.0"

usageText :: String
usageText =
  String.joinWith "\n"
    [ "phpurs " <> phpursVersion <> " - Autonomous PureScript-to-PHP compiler (embedded mu + PBO)"
    , ""
    , "Usage:"
    , "  phpurs [options]              Compile PureScript to PHP 8.4+"
    , "  phpurs init [dir] [--force]   Create a ready-to-run starter project"
    , ""
    , "Quick examples:"
    , "  phpurs init hello && cd hello && phpurs --main Main && php output/Main/main.mod.php"
    , "  phpurs --dev --watch --main Main                     # Fast incremental dev loop"
    , "  phpurs --main Main --bundle-only && php output/Main/main.bundle.php"
    , "  phpurs --main Main --autoload-path vendor/autoload.php"
    , ""
    , "Options:"
    , "  --main <Module>           Entry module name (default: Main)"
    , "  --output <dir>            Output / cache directory (default: output)"
    , "  --ffi <dir>               Additional PHP FFI search directory"
    , "  --dev                     Fast development profile (skips expensive optimizations)"
    , "  --release                 Optimized release profile (default)"
    , "  --watch                   Foreground watch mode: rebuild incrementally on changes"
    , "  --bundle                  Also emit a single-file main.bundle.php"
    , "  --bundle-only             Emit only main.bundle.php without modular PHP files"
    , "  --autoload-path <path>    Composer autoload.php path for generated entrypoints"
    , "  --rewrite-limit <int>     Optimizer rewrite limit (default: 10000)"
    , "  --purmeta-cache-mib <int> PBO purmeta cache budget in MiB"
    , "  --no-cache                Disable optional PHP module cache"
    , "  --profile-build           Write structured build profile JSON"
    , "  --profile-purmeta         Report PBO purmeta cache statistics"
    , "  --spago                   Compile Spago project directly via embedded mu (auto-enabled)"
    , "  --spago-test              Include test/**/*.purs when compiling a Spago project"
    , "  --spago-package <name>    Select a workspace package from spago.lock"
    , "  --sources <glob>          Compile explicit .purs file(s)/glob via mu (repeatable)"
    , "  --from-corefn             Read pre-generated TAST corefn.json files from --output"
    , "  --emit-tcorefn            Also emit corefn.json files when compiling via mu"
    , "  --force                   Bypass .mu-cache and recompile all modules"
    , "  --strict                  Fail on compiler warnings"
    , "  --censor-codes <csv>      Comma-separated warning codes to silence"
    , "  --json-errors             Emit diagnostics as JSON"
    , "  --verbose                 Print per-module codegen diagnostics"
    , "  -q, --quiet               Suppress progress and timing output on stderr"
    , "  -v, -V, --version         Print version and exit"
    , "  -h, --help                Show this help message"
    , ""
    , "Docs: https://github.com/0x000000000000000000001/phpurs/blob/main/docs/cli.md"
    ]

parseOptions :: Array String -> Either String Options
parseOptions cliArgs = do
  purmetaBudget <- PurmetaBudget.parseBudget cliArgs
  rewriteLimit <- RewriteLimit.parseLimit cliArgs
  let
    args = parseCLIArgs cliArgs
    devMode = Array.elem "--dev" cliArgs
    releaseMode = Array.elem "--release" cliArgs
    watchMode = Array.elem "--watch" cliArgs
    verbose = Array.elem "--verbose" cliArgs
    quiet = Array.elem "--quiet" cliArgs || Array.elem "-q" cliArgs
    fromCorefn = Array.elem "--from-corefn" cliArgs
  when (devMode && releaseMode) $
    Left "Choose either --dev or --release, not both."
  when (verbose && quiet) $
    Left "Choose either --verbose or --quiet, not both."
  when (watchMode && fromCorefn) $
    Left "--watch requires PureScript sources (--spago or --sources), not --from-corefn."
  let
    bundleOnly = Array.elem "--bundle-only" cliArgs
    emitBundle = args.bundle || bundleOnly
    emitModules = not bundleOnly
    spagoTest = Array.elem "--spago-test" cliArgs
    spagoMode = Array.elem "--spago" cliArgs || spagoTest
    spagoPackage = Array.head (collectOptionValues "--spago-package" cliArgs)
    sources = collectOptionValues "--sources" cliArgs
    censorCodes =
      Array.concatMap
        (\v -> Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") v)))
        (collectOptionValues "--censor-codes" cliArgs)
  pure
    { args
    , verbose
    , quiet
    , devMode
    , watchMode
    , emission: { emitModules, emitBundle }
    , outputDir: case Array.head (collectOptionValues "--output" cliArgs) of
        Just dir -> dir
        Nothing -> fromMaybe "output" args.mbOutputDir
    , explicitOutputDir:
        Array.elem "--output" cliArgs
          || Array.any (\a -> isJust (String.stripPrefix (Pattern "--output=") a)) cliArgs
    , profileBuild: Array.elem "--profile-build" cliArgs
    , purmetaBudget
    , rewriteLimit
    , profilePurmeta: Array.elem "--profile-purmeta" cliArgs
    , noCache: Array.elem "--no-cache" cliArgs
    , spagoMode
    , spagoTest
    , spagoPackage
    , sources
    , fromCorefn
    , emitTcorefn: Array.elem "--emit-tcorefn" cliArgs
    , forceBuild: Array.elem "--force" cliArgs
    , strictWarnings: Array.elem "--strict" cliArgs
    , jsonErrors: Array.elem "--json-errors" cliArgs
    , censorCodes
    , showHelp: Array.elem "--help" cliArgs || Array.elem "-h" cliArgs
    }
