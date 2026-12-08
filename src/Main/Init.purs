-- | Scaffold a zero-dependency PureScript + idiomatic PHP 8 starter project.
module Main.Init (runInit) where

import Prelude

import Data.Array as Array
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))
import Effect (Effect)
import Effect.Console as Console
import Node.Process as Process
import Phpurs.Frontend.MuHost as MuHost

type StarterFile = { path :: String, content :: String }

runInit :: Effect Unit -> Array String -> Effect Unit
runInit exitFailure initArgs = do
  let
    force = Array.elem "--force" initArgs
    unknownFlags = Array.filter (\a -> a /= "--force" && SCU.take 1 a == "-") initArgs
    positionals = Array.filter (\a -> SCU.take 1 a /= "-") initArgs
  case Array.head unknownFlags of
    Just bad -> do
      Console.error
        ( "[phpurs] error: unknown option for init: " <> bad <>
            " (expected: phpurs init [dir] [--force])"
        )
      exitFailure
    Nothing ->
      if Array.length positionals > 1 then do
        Console.error "[phpurs] error: phpurs init accepts at most one directory argument"
        exitFailure
      else
        scaffoldProject exitFailure force (Array.head positionals)

scaffoldProject :: Effect Unit -> Boolean -> Maybe String -> Effect Unit
scaffoldProject exitFailure force mbTarget = do
  cwd <- Process.cwd
  let
    rawDir = fromMaybe "." mbTarget
    dir = trimTrailingSlashes rawDir
    inCurrent = dir == "" || dir == "."
    joinDir rel = if inCurrent then rel else dir <> "/" <> rel
    pkgName = sanitizePackageName (baseName (if inCurrent then cwd else dir))
    srcDir = joinDir "src"
    files =
      [ { path: joinDir "spago.yaml", content: starterSpagoYaml pkgName }
      , { path: joinDir "src/Main.purs", content: starterMainPurs }
      , { path: joinDir "src/Main.php", content: starterMainPhp }
      , { path: joinDir ".gitignore", content: starterGitignore }
      ]
  conflict <- if force then pure Nothing else findFirstExisting (map _.path files)
  case conflict of
    Just existing -> do
      Console.error
        ("[phpurs] error: " <> existing <> " already exists (pass --force to overwrite)")
      exitFailure
    Nothing -> writeStarter exitFailure inCurrent dir joinDir srcDir files

writeStarter
  :: Effect Unit
  -> Boolean
  -> String
  -> (String -> String)
  -> String
  -> Array StarterFile
  -> Effect Unit
writeStarter exitFailure inCurrent dir joinDir srcDir files = do
  mkRes <- MuHost.mkdirAll srcDir
  if not mkRes.ok then do
    Console.error ("[phpurs] error: failed to create " <> srcDir <> ": " <> mkRes.error)
    exitFailure
  else do
    writeErr <- writeAllFiles files
    case writeErr of
      Just err -> do
        Console.error ("[phpurs] error: " <> err)
        exitFailure
      Nothing -> do
        let
          locLabel = if inCurrent then "current directory" else dir <> "/"
          cdStep = if inCurrent then [] else [ "  cd " <> dir ]
        MuHost.printLine $ String.joinWith "\n" $
          [ "Initialized phpurs project in " <> locLabel
          , "  " <> joinDir "spago.yaml"
          , "  " <> joinDir "src/Main.purs"
          , "  " <> joinDir "src/Main.php"
          , "  " <> joinDir ".gitignore"
          , ""
          , "Next steps:"
          ]
            <> cdStep
            <>
              [ "  phpurs --main Main && php output/Main/main.mod.php"
              , ""
              , "Single-file bundle:"
              , "  phpurs --main Main --bundle-only && php output/Main/main.bundle.php"
              ]

findFirstExisting :: Array String -> Effect (Maybe String)
findFirstExisting paths = go 0
  where
  go i = case Array.index paths i of
    Nothing -> pure Nothing
    Just p -> do
      ex <- MuHost.fileExists p
      if ex then pure (Just p) else go (i + 1)

writeAllFiles :: Array StarterFile -> Effect (Maybe String)
writeAllFiles files = go 0
  where
  go i = case Array.index files i of
    Nothing -> pure Nothing
    Just f -> do
      res <- MuHost.writeTextFile f.path f.content
      if not res.ok then pure (Just ("failed to write " <> f.path <> ": " <> res.error))
      else go (i + 1)

trimTrailingSlashes :: String -> String
trimTrailingSlashes s =
  if SCU.length s > 1 && SCU.takeRight 1 s == "/" then
    trimTrailingSlashes (SCU.dropRight 1 s)
  else s

baseName :: String -> String
baseName p =
  let
    parts = Array.filter (_ /= "") (String.split (Pattern "/") p)
  in
    fromMaybe "hello" (Array.last parts)

sanitizePackageName :: String -> String
sanitizePackageName raw =
  let
    lower = String.toLower raw
    chars = SCU.toCharArray lower
    keep c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-'
    cleaned = SCU.fromCharArray (map (\c -> if keep c then c else '-') chars)
    trimmed = trimHyphens cleaned
  in
    if trimmed == "" then "hello" else trimmed
  where
  trimHyphens s =
    let
      s1 = if SCU.take 1 s == "-" then trimHyphens (SCU.drop 1 s) else s
    in
      if SCU.takeRight 1 s1 == "-" then trimHyphens (SCU.dropRight 1 s1) else s1

starterSpagoYaml :: String -> String
starterSpagoYaml name = String.joinWith "\n"
  [ "package:"
  , "  name: " <> name
  , "  dependencies: []"
  , ""
  ]

starterMainPurs :: String
starterMainPurs = String.joinWith "\n"
  [ "module Main where"
  , ""
  , "foreign import data Effect :: Type -> Type"
  , "data Unit = Unit"
  , ""
  , "-- Pure PureScript ADT and tail-recursive loop (compiled to typed PHP 8)"
  , "data Greeting = Hello String"
  , ""
  , "message :: Greeting -> String"
  , "message (Hello target) = target"
  , ""
  , "fib :: Int -> Int"
  , "fib n = go n 0 1"
  , "  where"
  , "  go 0 a _ = a"
  , "  go k a b = go (subInt k 1) b (addInt a b)"
  , ""
  , "-- Ordinary PHP 8 FFI implemented in src/Main.php (zero runtime boilerplate)"
  , "foreign import addInt :: Int -> Int -> Int"
  , "foreign import subInt :: Int -> Int -> Int"
  , "foreign import printReport :: String -> Int -> Effect Unit"
  , ""
  , "main :: Effect Unit"
  , "main = printReport (message (Hello \"Hello from phpurs!\")) (fib 35)"
  , ""
  ]

starterMainPhp :: String
starterMainPhp = String.joinWith "\n"
  [ "<?php"
  , "declare(strict_types=1);"
  , ""
  , "function addInt(int $a, int $b): int"
  , "{"
  , "    return $a + $b;"
  , "}"
  , ""
  , "function subInt(int $a, int $b): int"
  , "{"
  , "    return $a - $b;"
  , "}"
  , ""
  , "function printReport(string $greeting, int $fib35): void"
  , "{"
  , "    echo $greeting . PHP_EOL;"
  , "    echo \"fib(35) = {$fib35}\" . PHP_EOL;"
  , "}"
  , ""
  ]

starterGitignore :: String
starterGitignore = String.joinWith "\n"
  [ "output/"
  , "vendor/"
  , ""
  ]
