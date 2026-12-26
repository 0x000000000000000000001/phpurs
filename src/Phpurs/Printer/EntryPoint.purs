-- | Pure rendering of executable entrypoints. Dependency selection and file
-- | writes belong to the build driver; startup behavior is shared here.
module Phpurs.Printer.EntryPoint
  ( EntryPointOptions
  , printModularEntryPoint
  , printBundleEntryPoint
  , printBundleFile
  , relativeAutoloadPath
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..), Replacement(..))
import Phpurs.Printer.Names (printGlobal)
import PureScript.Backend.Optimizer.CoreFn (ModuleName)

type EntryPointOptions =
  { mainModule :: String
  , outputDir :: String
  , cwd :: String
  , autoloadPath :: Maybe String
  , arities :: Map String Int
  }

-- | Dependencies arrive in the module loader's topological order.
printModularEntryPoint :: EntryPointOptions -> Array ModuleName -> String
printModularEntryPoint options dependencies =
  let
    requires = String.joinWith ""
      ( map (\name -> "require_once __DIR__ . '/../" <> unwrap name <> "/index.php';\n")
          dependencies
      )
  in
    "<?php\n" <> printStartup options <> requires <> printMainCall options

printBundleEntryPoint :: EntryPointOptions -> String
printBundleEntryPoint options =
  "namespace {\n" <> printStartup options <> printMainCall options <> "}\n"

-- | Assemble an executable bundle so Composer autoloading and the exception
-- | handler run before any module's top-level CAF initializers.
printBundleFile :: EntryPointOptions -> String -> String -> String
printBundleFile options header modulesBody =
  header
    <> "namespace {\n"
    <> printStartup options
    <> "}\n\n"
    <> modulesBody
    <> "\nnamespace {\n"
    <> printMainCall options
    <> "}\n"

escapeSingleQuoted :: String -> String
escapeSingleQuoted =
  String.replaceAll (Pattern "\\") (Replacement "\\\\")
    >>> String.replaceAll (Pattern "'") (Replacement "\\'")

isAbsPosix :: String -> Boolean
isAbsPosix p = SCU.take 1 p == "/"

normalizeSegments :: String -> Array String
normalizeSegments raw =
  let
    slashed = String.replaceAll (Pattern "\\") (Replacement "/") raw
    parts = String.split (Pattern "/") slashed
  in
    foldl step [] parts
  where
  step acc seg
    | seg == "" || seg == "." = acc
    | seg == ".." = Array.dropEnd 1 acc
    | otherwise = Array.snoc acc seg

commonPrefixLength :: Array String -> Array String -> Int
commonPrefixLength xs ys = go 0
  where
  go i = case Array.index xs i, Array.index ys i of
    Just a, Just b | a == b -> go (i + 1)
    _, _ -> i

-- | Compute the POSIX relative path from `<outputDir>/<mainModule>` to
-- | `<targetPath>` (resolved against `cwd` when non-empty).
relativeAutoloadPath :: String -> String -> String -> String -> String
relativeAutoloadPath cwd outputDir mainMod targetPath =
  let
    base = if cwd == "" then "/" else cwd
    entryAbs =
      if isAbsPosix outputDir then outputDir <> "/" <> mainMod
      else base <> "/" <> outputDir <> "/" <> mainMod
    targetAbs =
      if isAbsPosix targetPath then targetPath
      else base <> "/" <> targetPath
    entrySegs = normalizeSegments entryAbs
    targetSegs = normalizeSegments targetAbs
    common = commonPrefixLength entrySegs targetSegs
    ups = Array.replicate (Array.length entrySegs - common) ".."
    tailSegs = Array.drop common targetSegs
    rel = String.joinWith "/" (ups <> tailSegs)
  in
    if rel == "" then "." else rel

printAutoload :: EntryPointOptions -> String
printAutoload { cwd, outputDir, mainModule, autoloadPath } =
  let
    out = if outputDir == "" then "output" else outputDir
  in
    case autoloadPath of
      Just path ->
        let
          escaped = escapeSingleQuoted path
          missing =
            "else { fwrite(STDERR, 'FATAL: Composer autoload file not found: "
              <> escaped
              <> ". Run `composer install` or check `--autoload-path`.' . \"\\n\"); exit(1); }\n"
        in
          if isAbsPosix path then
            "$__phpursAutoload = false;\n"
              <> "if (file_exists('"
              <> escaped
              <> "')) { require_once '"
              <> escaped
              <> "'; $__phpursAutoload = true; }\n"
              <> missing
          else
            let
              rel = escapeSingleQuoted (relativeAutoloadPath cwd out mainModule path)
            in
              "$__phpursAutoload = false;\n"
                <> "if (file_exists(__DIR__ . '/"
                <> rel
                <> "')) { require_once __DIR__ . '/"
                <> rel
                <> "'; $__phpursAutoload = true; }\n"
                <> "elseif (file_exists('"
                <> escaped
                <> "')) { require_once '"
                <> escaped
                <> "'; $__phpursAutoload = true; }\n"
                <> missing
      Nothing ->
        let
          rel = escapeSingleQuoted (relativeAutoloadPath cwd out mainModule "vendor/autoload.php")
        in
          "$__phpursAutoload = false;\n"
            <> "if (file_exists(__DIR__ . '/"
            <> rel
            <> "')) { require_once __DIR__ . '/"
            <> rel
            <> "'; $__phpursAutoload = true; }\n"

printExceptionHandler :: String
printExceptionHandler =
  "set_exception_handler(function($e) use (&$__phpursAutoload) {\n"
    <> "  $msg = $e->getMessage();\n"
    <> "  echo 'FATAL: ' . $msg . \"\\n\";\n"
    <>
      "  if ($e instanceof \\Error && preg_match('/^(?:Class|Interface|Trait) \"([^\"]+)\" not found$|^Call to undefined function ([^(]+)\\(\\)$/', $msg, $m)) {\n"
    <> "    $sym = $m[1] !== '' ? $m[1] : $m[2];\n"
    <> "    if (!$__phpursAutoload) {\n"
    <>
      "      echo \"Hint: Composer autoload was not loaded. Run `composer install` (or pass `--autoload-path <path>` to phpurs) if `{$sym}` comes from a Composer package.\\n\";\n"
    <> "    } elseif (str_starts_with($sym, 'Amp\\\\') || str_starts_with($sym, 'Revolt\\\\')) {\n"
    <>
      "      echo \"Hint: `{$sym}` was not found in the loaded Composer autoloader. Install the required Amp/Revolt package with `composer require`.\\n\";\n"
    <> "    } else {\n"
    <>
      "      echo \"Hint: `{$sym}` was not found in the loaded Composer autoloader. Install the missing package with `composer require` and run `composer dump-autoload`.\\n\";\n"
    <> "    }\n"
    <> "  }\n"
    <> "  echo $e->getTraceAsString() . \"\\n\";\n"
    <> "  $GLOBALS['__phpurs_fatal_exit'] = true;\n"
    <> "  exit(1);\n"
    <> "});\n"

printStartup :: EntryPointOptions -> String
printStartup options = printAutoload options <> printExceptionHandler

-- | Keep draining Revolt (or the built-in Aff fallback loop) after main
-- | returns so asynchronous effects complete.
printMainCall :: EntryPointOptions -> String
printMainCall { mainModule, arities } =
  let
    main = printGlobal arities (Just (String.split (Pattern ".") mainModule)) "main"
  in
    main
      <> "();\n"
      <> "if (class_exists('\\\\Revolt\\\\EventLoop')) { \\Revolt\\EventLoop::run(); }\n"
      <> "elseif (class_exists('\\\\PhpursEventLoop', false)) { \\PhpursEventLoop::run(); }\n"
      <>
        "if (function_exists('\\\\Node\\\\Process\\\\getExitCodeImpl') && ($__phpursExit = \\Node\\Process\\getExitCodeImpl()) !== null) { exit($__phpursExit); }\n"
