-- | Parsed build options shared by the Main orchestration.
module Main.Options
  ( Options
  , expandArgs
  , parseOptions
  , phpursVersion
  , usageText
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.List (List(..))
import Data.List as List
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))
import Phpurs.Build.ModuleState (Emission)
import Phpurs.Build.PurmetaBudget as PurmetaBudget
import Phpurs.Build.RewriteLimit as RewriteLimit
import PureScript.Backend.Optimizer.App (CLIArgs)

type Options =
  { args :: CLIArgs
  , verbose :: Boolean
  , quiet :: Boolean
  , devMode :: Boolean
  , watchMode :: Boolean
  , daemon :: Boolean
  , noDaemon :: Boolean
  , daemonSocket :: Maybe String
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
  }

type RawScan =
  { mbMainModule :: Maybe String
  , mbAutoloadPath :: Maybe String
  , mbFfiDir :: Maybe String
  , mbOutputDir :: Maybe String
  , hasRewriteLimit :: Boolean
  , bundle :: Boolean
  , bundleOnly :: Boolean
  , devMode :: Boolean
  , releaseMode :: Boolean
  , watchMode :: Boolean
  , daemon :: Boolean
  , noDaemon :: Boolean
  , daemonSocket :: Maybe String
  , verbose :: Boolean
  , quiet :: Boolean
  , profileBuild :: Boolean
  , profilePurmeta :: Boolean
  , noCache :: Boolean
  , spago :: Boolean
  , spagoTest :: Boolean
  , spagoPackage :: Maybe String
  , sourcesRev :: List String
  , fromCorefn :: Boolean
  , emitTcorefn :: Boolean
  , forceBuild :: Boolean
  , strictWarnings :: Boolean
  , jsonErrors :: Boolean
  , censorRev :: List String
  }

emptyScan :: RawScan
emptyScan =
  { mbMainModule: Nothing
  , mbAutoloadPath: Nothing
  , mbFfiDir: Nothing
  , mbOutputDir: Nothing
  , hasRewriteLimit: false
  , bundle: false
  , bundleOnly: false
  , devMode: false
  , releaseMode: false
  , watchMode: false
  , daemon: false
  , noDaemon: false
  , daemonSocket: Nothing
  , verbose: false
  , quiet: false
  , profileBuild: false
  , profilePurmeta: false
  , noCache: false
  , spago: false
  , spagoTest: false
  , spagoPackage: Nothing
  , sourcesRev: Nil
  , fromCorefn: false
  , emitTcorefn: false
  , forceBuild: false
  , strictWarnings: false
  , jsonErrors: false
  , censorRev: Nil
  }

-- | Expand grouped Spago backend option strings (e.g. `"--bundle --main Main"`)
-- | while preserving spaces inside path values and `--flag=value with spaces`.
expandArgs :: Array String -> Array String
expandArgs = Array.concatMap expandOne
  where
  expandOne arg
    | shouldSplit arg = Array.filter (_ /= "") (String.split (Pattern " ") arg)
    | otherwise = [ arg ]
  shouldSplit s =
    SCU.take 1 s == "-"
      && String.contains (Pattern " ") s
      && case String.indexOf (Pattern "=") s, String.indexOf (Pattern " ") s of
        Just eqIdx, Just spIdx | eqIdx < spIdx -> String.contains (Pattern " -") s
        _, _ -> true

phpursVersion :: String
phpursVersion = "1.4.1"

usageText :: String
usageText =
  String.joinWith "\n"
    [ "phpurs " <> phpursVersion <> " - Autonomous PureScript-to-PHP compiler (embedded mu + PBO)"
    , ""
    , "Usage:"
    , "  phpurs [options]                                  Compile PureScript to PHP 8.4+"
    , "  phpurs init [dir] [--force]                       Create a ready-to-run starter project"
    , "  phpurs daemon <start|stop|status> [--socket path] Manage the opt-in build daemon"
    , ""
    , "Quick examples:"
    , "  phpurs init hello && cd hello && phpurs --main Main && php output/Main/main.mod.php"
    , "  phpurs --dev --daemon --main Main                    # Fast incremental builds via daemon"
    , "  phpurs --dev --watch --main Main                     # Fast incremental dev loop"
    , "  phpurs --main Main --bundle-only && php output/Main/main.bundle.php"
    , "  phpurs --main Main --autoload-path vendor/autoload.php"
    , ""
    , "Options:"
    , "  --main <Module>           Entry module name (default: auto-discover)"
    , "  --output <dir>            Output / cache directory (default: output)"
    , "  --ffi <dir>               Additional PHP FFI search directory"
    , "  --dev                     Fast development profile (skips expensive optimizations)"
    , "  --release                 Optimized release profile (default)"
    , "  --daemon                  Use the opt-in persistent build daemon (auto-starts if needed)"
    , "  --no-daemon               Force local execution (overrides PHPURS_DAEMON=1)"
    , "  --socket <path>           Custom Unix socket path for --daemon / phpurs daemon"
    , "  --watch                   Foreground watch mode: rebuild incrementally on changes"
    , "  --bundle                  Also emit a single-file main.bundle.php"
    , "  --bundle-only             Emit only main.bundle.php without modular PHP files"
    , "  --autoload-path <path>    Composer autoload.php path for generated entrypoints"
    , "  --rewrite-limit <int>     Optimizer rewrite limit (default: 10000)"
    , "  --purmeta-cache-mib <int> PBO purmeta cache budget in MiB (default: 64)"
    , "  --no-cache                Disable the PHP module cache"
    , "  --profile-build           Write structured build profile JSON to stderr"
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

keepFirst :: Maybe String -> String -> Maybe String
keepFirst existing val = case existing of
  Just _ -> existing
  Nothing -> Just val

applyValueFlag :: String -> String -> RawScan -> Maybe RawScan
applyValueFlag flag val st = case flag of
  "--main" -> Just (st { mbMainModule = keepFirst st.mbMainModule val })
  "--output" -> Just (st { mbOutputDir = keepFirst st.mbOutputDir val })
  "--ffi" -> Just (st { mbFfiDir = keepFirst st.mbFfiDir val })
  "--autoload-path" -> Just (st { mbAutoloadPath = keepFirst st.mbAutoloadPath val })
  "--socket" -> Just (st { daemonSocket = keepFirst st.daemonSocket val })
  "--spago-package" -> Just (st { spagoPackage = keepFirst st.spagoPackage val })
  "--sources" -> Just (st { sourcesRev = Cons val st.sourcesRev })
  "--censor-codes" -> Just (st { censorRev = Cons val st.censorRev })
  "--rewrite-limit" -> Just (st { hasRewriteLimit = true })
  "--purmeta-cache-mib" -> Just st
  _ -> Nothing

applyBoolFlag :: String -> RawScan -> Maybe RawScan
applyBoolFlag flag st = case flag of
  "--dev" -> Just (st { devMode = true })
  "--release" -> Just (st { releaseMode = true })
  "--watch" -> Just (st { watchMode = true })
  "--daemon" -> Just (st { daemon = true })
  "--no-daemon" -> Just (st { noDaemon = true })
  "--verbose" -> Just (st { verbose = true })
  "--quiet" -> Just (st { quiet = true })
  "-q" -> Just (st { quiet = true })
  "--bundle" -> Just (st { bundle = true })
  "--bundle-only" -> Just (st { bundleOnly = true })
  "--profile-build" -> Just (st { profileBuild = true })
  "--profile-purmeta" -> Just (st { profilePurmeta = true })
  "--no-cache" -> Just (st { noCache = true })
  "--spago" -> Just (st { spago = true })
  "--spago-test" -> Just (st { spagoTest = true })
  "--from-corefn" -> Just (st { fromCorefn = true })
  "--emit-tcorefn" -> Just (st { emitTcorefn = true })
  "--force" -> Just (st { forceBuild = true })
  "--strict" -> Just (st { strictWarnings = true })
  "--json-errors" -> Just (st { jsonErrors = true })
  "--help" -> Just st
  "-h" -> Just st
  "--version" -> Just st
  "-V" -> Just st
  "-v" -> Just st
  _ -> Nothing

isValueFlag :: String -> Boolean
isValueFlag flag = isJust (applyValueFlag flag "" emptyScan)

scanArgs :: Array String -> Either String RawScan
scanArgs args = go 0 emptyScan
  where
  go i st = case Array.index args i of
    Nothing -> Right st
    Just arg -> case applyBoolFlag arg st of
      Just st' -> go (i + 1) st'
      Nothing
        | isValueFlag arg -> case Array.index args (i + 1) of
            Nothing -> Left ("Missing value for " <> arg)
            Just val -> case applyValueFlag arg val st of
              Just st' -> go (i + 2) st'
              Nothing -> Left ("Unknown option: " <> arg <> " (run 'phpurs --help' for usage)")
        | otherwise -> case splitEquals arg of
            Just { flag, val } -> case applyValueFlag flag val st of
              Just st' -> go (i + 1) st'
              Nothing -> Left ("Unknown option: " <> arg <> " (run 'phpurs --help' for usage)")
            Nothing
              | SCU.take 1 arg == "-" ->
                  Left ("Unknown option: " <> arg <> " (run 'phpurs --help' for usage)")
              | otherwise -> go (i + 1) st

splitEquals :: String -> Maybe { flag :: String, val :: String }
splitEquals arg = case String.indexOf (Pattern "=") arg of
  Nothing -> Nothing
  Just idx -> Just { flag: SCU.take idx arg, val: SCU.drop (idx + 1) arg }

validateConflicts :: RawScan -> Either String Unit
validateConflicts scan = do
  when (scan.devMode && scan.releaseMode) $
    Left "Choose either --dev or --release, not both."
  when (scan.verbose && scan.quiet) $
    Left "Choose either --verbose or --quiet, not both."
  when (scan.watchMode && scan.fromCorefn) $
    Left "--watch requires PureScript sources (--spago or --sources), not --from-corefn."
  when (scan.daemon && scan.noDaemon) $
    Left "Choose either --daemon or --no-daemon, not both."
  when (scan.daemon && scan.watchMode) $
    Left "--daemon cannot be combined with --watch."

splitCensorCodes :: Array String -> Array String
splitCensorCodes =
  Array.concatMap (\v -> Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") v)))

parseOptions :: Array String -> Either String Options
parseOptions rawArgs = do
  let cliArgs = expandArgs rawArgs
  purmetaBudget <- PurmetaBudget.parseBudget cliArgs
  rewriteLimit <- RewriteLimit.parseLimit cliArgs
  scan <- scanArgs cliArgs
  validateConflicts scan
  let
    args =
      { mbMainModule: scan.mbMainModule
      , mbAutoloadPath: scan.mbAutoloadPath
      , mbFfiDir: scan.mbFfiDir
      , mbOutputDir: scan.mbOutputDir
      , mbRewriteLimit: if scan.hasRewriteLimit then Just rewriteLimit else Nothing
      , bundle: scan.bundle
      }
  pure
    { args
    , verbose: scan.verbose
    , quiet: scan.quiet
    , devMode: scan.devMode
    , watchMode: scan.watchMode
    , daemon: scan.daemon
    , noDaemon: scan.noDaemon
    , daemonSocket: scan.daemonSocket
    , emission: { emitModules: not scan.bundleOnly, emitBundle: scan.bundle || scan.bundleOnly }
    , outputDir: fromMaybe "output" scan.mbOutputDir
    , explicitOutputDir: isJust scan.mbOutputDir
    , profileBuild: scan.profileBuild
    , purmetaBudget
    , rewriteLimit
    , profilePurmeta: scan.profilePurmeta
    , noCache: scan.noCache
    , spagoMode: scan.spago || scan.spagoTest || isJust scan.spagoPackage
    , spagoTest: scan.spagoTest
    , spagoPackage: scan.spagoPackage
    , sources: Array.fromFoldable (List.reverse scan.sourcesRev)
    , fromCorefn: scan.fromCorefn
    , emitTcorefn: scan.emitTcorefn
    , forceBuild: scan.forceBuild
    , strictWarnings: scan.strictWarnings
    , jsonErrors: scan.jsonErrors
    , censorCodes: splitCensorCodes (Array.fromFoldable (List.reverse scan.censorRev))
    }
