-- | Workspace snapshot, stat comparison, build identity keys, and LRU hygiene
-- | for the opt-in persistent build daemon.
module Main.Daemon.Snapshot
  ( CachedWorkspace
  , WarmRequestHandles
  , WarmWorkspaceEntry
  , buildKey
  , enforceLruCap
  , evictOutScope
  , resolveAgainst
  , snapshotWorkspace
  , statsMatch
  , stripBuildFooters
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Ref (Ref)
import Main.Options (Options)
import Mu.Api (StatItem, WarmMuCache)
import Mu.Module.Externs (ManifestEntry, decodeManifestWith)
import Phpurs.Build.DaemonHost (CaptureResult)
import Phpurs.Build.WarmState (WarmBackendState)
import Phpurs.Frontend.Compile (DaemonWarmState)
import Phpurs.Frontend.MuHost as Host
import Phpurs.Frontend.MuHost.Fs as HostFs
import Phpurs.Frontend.Path (dedupPreserve, joinPath)
import Phpurs.Frontend.SpagoSources (SpagoProject)

type CachedWorkspace =
  { outScopeKey :: String
  , modKeys :: Array String
  , structPaths :: Array String
  , structStats :: Array StatItem
  , watchedPaths :: Array String
  , watchedStats :: Array StatItem
  , cachedProject :: Maybe SpagoProject
  , cachedStdout :: String
  , cachedStderr :: String
  , lastUsed :: Int
  }

type WarmWorkspaceEntry =
  { muCache :: WarmMuCache
  , backend :: WarmBackendState
  , lastUsed :: Int
  }

type WarmRequestHandles =
  { frontend :: Ref DaemonWarmState
  , backend :: Ref WarmBackendState
  , trustFfiSnapshot :: Boolean
  }

snapshotWorkspace
  :: String
  -> String
  -> Options
  -> Maybe SpagoProject
  -> Int
  -> CaptureResult
  -> Effect (Maybe CachedWorkspace)
snapshotWorkspace cwd absOut options mbProj tick captured = do
  let manifestPath = joinPath (joinPath absOut ".mu-cache") "manifest.txt"
  mRes <- Host.readTextFile manifestPath
  if not mRes.ok then pure Nothing
  else case decodeManifestWith Host.muHost.perf mRes.value of
    Left _ -> pure Nothing
    Right entries ->
      if Array.null entries then pure Nothing
      else buildSnapshot cwd absOut manifestPath options mbProj tick captured entries

buildSnapshot
  :: String
  -> String
  -> String
  -> Options
  -> Maybe SpagoProject
  -> Int
  -> CaptureResult
  -> Array ManifestEntry
  -> Effect (Maybe CachedWorkspace)
buildSnapshot cwd absOut manifestPath options mbProj tick captured entries = do
  let
    useSpago = options.spagoMode || Array.null options.sources
    pursPaths = map (\e -> resolveAgainst cwd e.sourcePath) entries
    localDirs = collectLocalWatchPaths cwd useSpago options.spagoTest options.sources mbProj
      pursPaths
  ffiPaths <- collectFfiPaths cwd options pursPaths
  let
    metaPaths = collectProjectMetaPaths cwd options
    outVerify = collectOutputVerifyPaths absOut manifestPath options entries
    structPaths = dedupPreserve (metaPaths <> localDirs <> ffiPaths)
    watchedPaths = dedupPreserve (structPaths <> pursPaths <> outVerify)
  watchedStats <- HostFs.statFilesPar watchedPaths
  pure $ Just
    { outScopeKey: cwd <> "\x00" <> absOut
    , modKeys: map _.modKey entries
    , structPaths
    , structStats: Array.take (Array.length structPaths) watchedStats
    , watchedPaths
    , watchedStats
    , cachedProject: mbProj
    , cachedStdout: captured.stdout
    , cachedStderr: stripBuildFooters captured.stderr
    , lastUsed: tick
    }

collectProjectMetaPaths :: String -> Options -> Array String
collectProjectMetaPaths cwd options =
  let
    useSpago = options.spagoMode || Array.null options.sources
    spagoFiles =
      if useSpago then
        [ resolveAgainst cwd "spago.yaml"
        , resolveAgainst cwd "spago.lock"
        ]
      else []
    composerFiles =
      [ resolveAgainst cwd "composer.json"
      , resolveAgainst cwd "vendor/autoload.php"
      , resolveAgainst cwd "vendor/composer/installed.json"
      ]
    explicitAutoload = case options.args.mbAutoloadPath of
      Just p | p /= "" -> [ resolveAgainst cwd p ]
      _ -> []
  in
    spagoFiles <> composerFiles <> explicitAutoload

collectFfiPaths :: String -> Options -> Array String -> Effect (Array String)
collectFfiPaths cwd options pursPaths = do
  let companionCandidates = Array.mapMaybe pursToPhpPath pursPaths
  compStats <-
    if Array.null companionCandidates then pure []
    else HostFs.statFilesPar companionCandidates
  let
    existingComp = Array.mapMaybe (\s -> if s.exists then Just s.path else Nothing) compStats
    ffiDirPaths = case options.args.mbFfiDir of
      Just dir | dir /= "" -> [ resolveAgainst cwd dir ]
      _ -> []
  ffiPhpPaths <-
    if Array.null ffiDirPaths then pure []
    else Host.expandGlobs (map (\d -> joinPath d "**/*.php") ffiDirPaths)
  let
    ffiSubDirs = Array.concatMap (\d -> Array.concatMap (ancestorDirs d) ffiPhpPaths) ffiDirPaths
  pure (ffiDirPaths <> ffiSubDirs <> existingComp <> ffiPhpPaths)

collectOutputVerifyPaths
  :: String -> String -> Options -> Array ManifestEntry -> Array String
collectOutputVerifyPaths absOut manifestPath options entries =
  let
    firstMod = map _.modKey (Array.head entries)
    lastMod = map _.modKey (Array.last entries)
    runtimeFile =
      if options.emission.emitModules then [ joinPath absOut "runtime.php" ] else []
    rootBundle =
      if options.emission.emitBundle && options.args.mbMainModule == Nothing then
        [ joinPath absOut "bundle.php" ]
      else []
    mainVerify = case options.args.mbMainModule of
      Just m ->
        let
          mDir = joinPath absOut m
        in
          ( if options.emission.emitModules then
              [ joinPath mDir "index.php", joinPath mDir "main.mod.php" ]
            else []
          )
            <> (if options.emission.emitBundle then [ joinPath mDir "main.bundle.php" ] else [])
      Nothing -> []
    modSamples =
      if options.emission.emitModules then
        Array.catMaybes
          [ map (\k -> joinPath (joinPath absOut k) "index.php") firstMod
          , map (\k -> joinPath (joinPath absOut k) "index.php") lastMod
          ]
      else []
    cacheDir = joinPath absOut ".phpurs-cache"
  in
    [ absOut
    , joinPath absOut ".phpurs-outputs.json"
    , manifestPath
    , joinPath (joinPath absOut ".mu-cache") "externs.pack"
    , joinPath cacheDir "meta-index-v4.bin"
    , joinPath cacheDir "disk-stat-v1.bin"
    ]
      <> runtimeFile
      <> rootBundle
      <> mainVerify
      <> modSamples

enforceLruCap
  :: forall r. Int -> Map String { lastUsed :: Int | r } -> Map String { lastUsed :: Int | r }
enforceLruCap cap cache =
  if Map.size cache <= cap then cache
  else case findOldest (Map.toUnfoldable cache :: Array (Tuple String { lastUsed :: Int | r })) of
    Nothing -> cache
    Just oldestKey -> enforceLruCap cap (Map.delete oldestKey cache)
  where
  findOldest entries =
    map _.key $ foldl
      ( \acc (Tuple k v) -> case acc of
          Nothing -> Just { key: k, used: v.lastUsed }
          Just best -> if v.lastUsed < best.used then Just { key: k, used: v.lastUsed } else acc
      )
      Nothing
      entries

evictOutScope :: String -> Map String CachedWorkspace -> Map String CachedWorkspace
evictOutScope scopeKey cache =
  foldl
    (\acc (Tuple k v) -> if v.outScopeKey == scopeKey then acc else Map.insert k v acc)
    Map.empty
    (Map.toUnfoldable cache :: Array (Tuple String CachedWorkspace))

statsMatch :: Array StatItem -> Array StatItem -> Boolean
statsMatch a b =
  Array.length a == Array.length b && go 0 (Array.length a)
  where
  go i n
    | i >= n = true
    | otherwise = case Array.index a i, Array.index b i of
        Just x, Just y ->
          x.exists == y.exists && x.mtimeNs == y.mtimeNs && x.size == y.size && go (i + 1) n
        _, _ -> false

stripBuildFooters :: String -> String
stripBuildFooters s =
  let
    lines = String.split (Pattern "\n") s
    isFooter l =
      isJust (String.stripPrefix (Pattern "[phpurs] backend total:") l)
        || isJust (String.stripPrefix (Pattern "[phpurs] cache:") l)
    filtered = Array.filter (not <<< isFooter) lines
    joined = String.joinWith "\n" filtered
  in
    if joined == "" || joined == "\n" then "" else joined

buildKey :: String -> String -> Options -> String
buildKey cwd absOut opts =
  String.joinWith "\x1f"
    [ cwd
    , absOut
    , if opts.devMode then "dev" else "rel"
    , if opts.emission.emitModules then "m1" else "m0"
    , if opts.emission.emitBundle then "b1" else "b0"
    , if opts.spagoMode then "sp1" else "sp0"
    , if opts.spagoTest then "st1" else "st0"
    , fromMaybe "" opts.spagoPackage
    , String.joinWith "\x1e" opts.sources
    , fromMaybe "" opts.args.mbFfiDir
    , fromMaybe "" opts.args.mbMainModule
    , fromMaybe "" opts.args.mbAutoloadPath
    , if opts.emitTcorefn then "tc1" else "tc0"
    , if opts.strictWarnings then "sw1" else "sw0"
    , String.joinWith "," (Array.sort opts.censorCodes)
    , if opts.jsonErrors then "je1" else "je0"
    , if opts.quiet then "q1" else "q0"
    , if opts.verbose then "v1" else "v0"
    , if opts.profileBuild then "pb1" else "pb0"
    , show opts.rewriteLimit
    , fromMaybe "" (map show opts.purmetaBudget)
    , if opts.profilePurmeta then "pp1" else "pp0"
    ]

resolveAgainst :: String -> String -> String
resolveAgainst cwd p
  | SCU.take 1 p == "/" = p
  | p == "." || p == "" = cwd
  | SCU.take 2 p == "./" = joinPath cwd (SCU.drop 2 p)
  | otherwise = joinPath cwd p

parentDirOf :: String -> Maybe String
parentDirOf p = case String.lastIndexOf (Pattern "/") p of
  Nothing -> Nothing
  Just idx | idx <= 0 -> Nothing
  Just idx -> Just (SCU.take idx p)

isUnderRoot :: String -> String -> Boolean
isUnderRoot root path =
  let
    prefix = if SCU.takeRight 1 root == "/" then root else root <> "/"
  in
    SCU.take (SCU.length prefix) path == prefix

ancestorDirs :: String -> String -> Array String
ancestorDirs root path =
  if isUnderRoot root path then go path []
  else case parentDirOf path of
    Nothing -> []
    Just par -> [ par ]
  where
  go cur acc = case parentDirOf cur of
    Nothing -> acc
    Just par ->
      if par == root then
        if Array.null acc then [ par ] else acc
      else if isUnderRoot root par then
        go par (Array.snoc acc par)
      else
        Array.snoc acc par

globStaticRoot :: String -> String -> Maybe String
globStaticRoot cwd pat =
  let
    cut = foldl minMaybe Nothing
      [ String.indexOf (Pattern "*") pat
      , String.indexOf (Pattern "?") pat
      , String.indexOf (Pattern "[") pat
      ]
  in
    case cut of
      Nothing -> parentDirOf (resolveAgainst cwd pat)
      Just i ->
        let
          prefix = trimSlash (SCU.take i pat)
        in
          if prefix == "" then Just cwd else Just (resolveAgainst cwd prefix)
  where
  minMaybe Nothing x = x
  minMaybe x Nothing = x
  minMaybe (Just a) (Just b) = Just (min a b)

  trimSlash s =
    if SCU.length s > 1 && SCU.takeRight 1 s == "/" then trimSlash (SCU.dropRight 1 s)
    else s

collectLocalWatchPaths
  :: String
  -> Boolean
  -> Boolean
  -> Array String
  -> Maybe SpagoProject
  -> Array String
  -> Array String
collectLocalWatchPaths cwd useSpago spagoTest sources mbProj pursPaths =
  let
    globRoots = Array.mapMaybe (globStaticRoot cwd) sources
    pkgLocalDirs = case mbProj of
      Nothing -> []
      Just proj ->
        Array.mapMaybe
          (\d -> if isSpagoCachePath d then Nothing else Just (resolveAgainst cwd d))
          proj.packageDirs
    pkgWatch = Array.concatMap
      ( \d ->
          [ joinPath d "spago.yaml", joinPath d "src" ]
            <> (if spagoTest then [ joinPath d "test" ] else [])
            <> (if d == cwd then [] else ancestorDirs cwd d)
      )
      pkgLocalDirs
    defaultRoots =
      (if useSpago then [ resolveAgainst cwd "src" ] else [])
        <> (if spagoTest then [ resolveAgainst cwd "test" ] else [])
    localRoots = dedupPreserve (globRoots <> pkgLocalDirs)
    pursDirs = Array.concatMap
      ( \p ->
          if isSpagoCachePath p then []
          else
            ancestorDirs cwd p
              <> Array.concatMap (\r -> if isUnderRoot r p then ancestorDirs r p else []) localRoots
      )
      pursPaths
  in
    dedupPreserve (pursDirs <> defaultRoots <> globRoots <> pkgWatch)

isSpagoCachePath :: String -> Boolean
isSpagoCachePath p =
  String.contains (Pattern "/.spago/") p || SCU.take 7 p == ".spago/"

pursToPhpPath :: String -> Maybe String
pursToPhpPath p =
  if SCU.takeRight 5 p == ".purs" then Just (SCU.dropRight 5 p <> ".php")
  else Nothing
