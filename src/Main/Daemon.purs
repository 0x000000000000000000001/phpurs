-- | Opt-in persistent Unix-socket build daemon (`phpurs daemon` / `phpurs --daemon`).
-- | Keeps warm in-memory workspace snapshots, `WarmMuCache` interfaces, PackCache,
-- | and worker pools across invocations with byte-identical parity to cold CLI builds.
module Main.Daemon
  ( maybeShowDaemonTip
  , runAffSync
  , runDaemonCommand
  , runViaDaemonClient
  , shouldUseDaemon
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Int as Int
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.String.Pattern (Pattern(..))
import Data.String as String
import Effect (Effect)
import Effect.Aff (Aff, runAff_)
import Effect.Console as Console
import Effect.Exception (message)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Main.Daemon.Snapshot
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
  )
import Main.Options (Options)
import Main.Options as Options
import Mu.Api (emptyWarmMuCache)
import Phpurs.Budget (daemonMaxWorkspaces, daemonTipThresholdMs)
import Phpurs.Build.DaemonHost as Host
import Phpurs.Build.Metrics as Metrics
import Phpurs.Build.WarmState (emptyWarmBackendState)
import Phpurs.Frontend.MuHost as MuHost
import Phpurs.Frontend.MuHost.Fs as HostFs
import Phpurs.Frontend.Path (joinPath)
import PureScript.Backend.Optimizer.Cache (beginPurmetaBuild)

type BuildRunner = Maybe WarmRequestHandles -> Options -> Effect Int

type DaemonState =
  { cacheRef :: Ref (Map String CachedWorkspace)
  , warmRef :: Ref (Map String WarmWorkspaceEntry)
  , tickRef :: Ref Int
  }

-- | Block synchronously on an `Aff Unit` inside the daemon worker loop.
runAffSync :: Aff Unit -> Effect (Either String Unit)
runAffSync aff = do
  latch <- Host.newLatch
  runAff_
    ( case _ of
        Right _ -> Host.signalLatch latch false ""
        Left err -> Host.signalLatch latch true (message err)
    )
    aff
  res <- Host.waitLatch latch
  pure (if res.ok then Right unit else Left res.error)

-- | Determine whether the CLI should route this build through the opt-in daemon.
shouldUseDaemon :: Options -> Effect Boolean
shouldUseDaemon options
  | options.watchMode || options.noDaemon = pure false
  | options.daemon = pure true
  | options.noCache || options.fromCorefn = pure false
  | otherwise = Host.daemonEnvEnabled

-- | Print a non-intrusive TTY tip when a local non-daemon build exceeds the threshold.
maybeShowDaemonTip :: Boolean -> Options -> Number -> Effect Unit
maybeShowDaemonTip allowTip options elapsedMs =
  when
    ( allowTip && Host.isDaemonSupported && not options.quiet && not options.jsonErrors
        && not options.profileBuild
        && not options.noDaemon
        && elapsedMs >= daemonTipThresholdMs
    )
    do
      tty <- Host.isInteractiveStderr
      when tty $
        Console.error
          "[phpurs] tip: pass --daemon (or set PHPURS_DAEMON=1) for faster incremental rebuilds"

-- | Client fast-path for `phpurs --daemon ...`: strips daemon flags, auto-starts
-- | the daemon if needed, forwards stdout/stderr, and signals local fallback on failure.
runViaDaemonClient
  :: Maybe String -> Array String -> Effect { fallback :: Boolean, exitCode :: Int }
runViaDaemonClient mbSocket rawArgs
  | not Host.isDaemonSupported = pure { fallback: true, exitCode: 0 }
  | otherwise = do
      sockPath <- resolveSocket mbSocket
      Host.daemonClientBuild sockPath (stripDaemonFlags rawArgs)

-- | Dispatch `phpurs daemon <start|stop|status|serve> [--socket <path>]`.
runDaemonCommand :: Effect Unit -> BuildRunner -> Array String -> Effect Unit
runDaemonCommand exitFailure runBuild rawTail =
  if not Host.isDaemonSupported then do
    Console.error "[phpurs] error: persistent daemon mode requires the native phpurs-native binary"
    exitFailure
  else case parseDaemonSubcommand (Options.expandArgs rawTail) of
    Left err -> do
      Console.error ("[phpurs] error: " <> err)
      exitFailure
    Right cmd -> do
      sockPath <- resolveSocket cmd.socket
      dispatchAction exitFailure runBuild cmd.action sockPath

dispatchAction :: Effect Unit -> BuildRunner -> String -> String -> Effect Unit
dispatchAction exitFailure runBuild action sockPath = case action of
  "start" -> do
    res <- Host.daemonStart sockPath
    if res.ok then Console.log res.message
    else Console.error ("[phpurs] error: " <> res.message) *> exitFailure
  "stop" -> do
    res <- Host.daemonStop sockPath
    if res.ok then Console.log res.message
    else Console.error ("[phpurs] error: " <> res.message) *> exitFailure
  "status" -> do
    res <- Host.daemonStatus sockPath
    Console.log res.message
    when (not res.running) exitFailure
  "serve" ->
    runServe exitFailure runBuild sockPath
  other -> do
    Console.error ("[phpurs] error: unknown daemon action: " <> other)
    exitFailure

runServe :: Effect Unit -> BuildRunner -> String -> Effect Unit
runServe exitFailure runBuild sockPath = do
  Host.exitProcessArena
  bindRes <- Host.daemonBind sockPath
  if not bindRes.ok then do
    Console.error ("[phpurs] error: " <> bindRes.error)
    exitFailure
  else do
    cacheRef <- Ref.new Map.empty
    warmRef <- Ref.new Map.empty
    tickRef <- Ref.new 0
    serveLoop bindRes.server { cacheRef, warmRef, tickRef } runBuild

serveLoop :: Host.DaemonServer -> DaemonState -> BuildRunner -> Effect Unit
serveLoop server st runBuild = do
  req <- Host.daemonAccept server
  case req.kind of
    "eof" ->
      Host.daemonCloseServer server
    "stop" -> do
      Host.daemonReplyStop req.conn
      Host.daemonCloseServer server
    "status" -> do
      wsCount <- Map.size <$> Ref.read st.cacheRef
      Host.daemonReplyStatus req.conn server wsCount
      serveLoop server st runBuild
    "build" -> do
      reply <- handleBuildRequest st runBuild req.cwd req.args
      Host.daemonReplyBuild req.conn reply.exitCode reply.stdout reply.stderr
      Host.runDetached beginPurmetaBuild
      serveLoop server st runBuild
    _ ->
      serveLoop server st runBuild

handleBuildRequest
  :: DaemonState -> BuildRunner -> String -> Array String -> Effect Host.CaptureResult
handleBuildRequest st runBuild cwd rawArgs = do
  t0 <- Metrics.now
  case Options.parseOptions (Options.expandArgs rawArgs) of
    Left err ->
      pure { exitCode: 1, stdout: "", stderr: "[phpurs] error: " <> err <> "\n" }
    Right options -> do
      let
        absOut = resolveAgainst cwd options.outputDir
        outScopeKey = cwd <> "\x00" <> absOut
        bKey = buildKey cwd absOut options
        eligibleNoOp =
          not options.forceBuild && not options.noCache && not options.fromCorefn
            && not options.profileBuild
            && not options.verbose
      mbPrev <-
        if options.noCache || options.fromCorefn then pure Nothing
        else Map.lookup bKey <$> Ref.read st.cacheRef
      hit <- tryNoOpHit st outScopeKey bKey t0 options eligibleNoOp mbPrev
      case hit of
        Just reply -> pure reply
        Nothing -> executeFreshBuild st runBuild cwd absOut outScopeKey bKey options mbPrev

tryNoOpHit
  :: DaemonState
  -> String
  -> String
  -> Number
  -> Options
  -> Boolean
  -> Maybe CachedWorkspace
  -> Effect (Maybe Host.CaptureResult)
tryNoOpHit st outScopeKey bKey t0 options eligibleNoOp = case _ of
  Just entry | eligibleNoOp -> do
    curStats <- HostFs.statFilesPar entry.watchedPaths
    if not (statsMatch entry.watchedStats curStats) then pure Nothing
    else do
      tick <- Ref.modify (_ + 1) st.tickRef
      Ref.modify_ (Map.insert bKey (entry { lastUsed = tick })) st.cacheRef
      Ref.modify_
        ( \wm -> case Map.lookup outScopeKey wm of
            Just w -> Map.insert outScopeKey (w { lastUsed = tick }) wm
            Nothing -> wm
        )
        st.warmRef
      t1 <- Metrics.now
      let
        timingLine =
          if options.quiet then ""
          else "[phpurs] backend total: " <> show (Int.round (t1 - t0)) <> " ms\n"
      pure $ Just
        { exitCode: 0
        , stdout: entry.cachedStdout
        , stderr: entry.cachedStderr <> timingLine
        }
  _ -> pure Nothing

executeFreshBuild
  :: DaemonState
  -> BuildRunner
  -> String
  -> String
  -> String
  -> String
  -> Options
  -> Maybe CachedWorkspace
  -> Effect Host.CaptureResult
executeFreshBuild st runBuild cwd absOut outScopeKey bKey options mbPrev = do
  let manifestPath = joinPath (joinPath absOut ".mu-cache") "manifest.txt"
  manifestExists <- MuHost.fileExists manifestPath
  canReusePaths <- case mbPrev of
    Just prev | manifestExists && not options.forceBuild && not (Array.null prev.structPaths) -> do
      curStruct <- HostFs.statFilesPar prev.structPaths
      pure (statsMatch prev.structStats curStruct)
    _ -> pure false
  Ref.modify_ (evictOutScope outScopeKey) st.cacheRef
  reqWarmRef <- prepareWarmRef st outScopeKey options manifestExists canReusePaths mbPrev
  captured <- Host.runCapturedInDir cwd (\_ -> runBuild reqWarmRef options)
  when (captured.exitCode == 0 && not options.noCache && not options.fromCorefn) $
    recordFreshSuccess st cwd absOut outScopeKey bKey options canReusePaths mbPrev reqWarmRef
      captured
  pure captured

prepareWarmRef
  :: DaemonState
  -> String
  -> Options
  -> Boolean
  -> Boolean
  -> Maybe CachedWorkspace
  -> Effect (Maybe WarmRequestHandles)
prepareWarmRef st outScopeKey options manifestExists canReusePaths mbPrev
  | options.noCache || options.fromCorefn = pure Nothing
  | otherwise = do
      warmMap <- Ref.read st.warmRef
      let
        resetWarm = options.forceBuild || not manifestExists
        initMu =
          if resetWarm then emptyWarmMuCache
          else case Map.lookup outScopeKey warmMap of
            Just e -> e.muCache
            Nothing -> emptyWarmMuCache
        initBackend =
          if resetWarm then emptyWarmBackendState
          else case Map.lookup outScopeKey warmMap of
            Just e -> e.backend
            Nothing -> emptyWarmBackendState
        initProj = case mbPrev of
          Just prev | canReusePaths -> prev.cachedProject
          _ -> Nothing
      frontend <- Ref.new { muCache: Just initMu, project: initProj }
      backend <- Ref.new initBackend
      pure (Just { frontend, backend, trustFfiSnapshot: canReusePaths })

recordFreshSuccess
  :: DaemonState
  -> String
  -> String
  -> String
  -> String
  -> Options
  -> Boolean
  -> Maybe CachedWorkspace
  -> Maybe WarmRequestHandles
  -> Host.CaptureResult
  -> Effect Unit
recordFreshSuccess st cwd absOut outScopeKey bKey options canReusePaths mbPrev reqWarm captured =
  do
    tick <- Ref.modify (_ + 1) st.tickRef
    warmOut <- case reqWarm of
      Just handles -> do
        ws <- Ref.read handles.frontend
        wb <- Ref.read handles.backend
        case ws.muCache of
          Just updated ->
            Ref.modify_
              ( enforceLruCap daemonMaxWorkspaces <<< Map.insert outScopeKey
                  { muCache: updated, backend: wb, lastUsed: tick }
              )
              st.warmRef
          Nothing -> pure unit
        pure { proj: ws.project, modKeys: map (map _.modKey <<< _.manifestEntries) ws.muCache }
      Nothing -> pure { proj: Nothing, modKeys: Nothing }
    mbSnapshot <- case mbPrev, warmOut.modKeys of
      Just prev, Just newKeys | canReusePaths && newKeys == prev.modKeys -> do
        newStats <- HostFs.statFilesPar prev.watchedPaths
        pure $ Just
          ( prev
              { watchedStats = newStats
              , cachedProject = warmOut.proj
              , cachedStdout = captured.stdout
              , cachedStderr = stripBuildFooters captured.stderr
              , lastUsed = tick
              }
          )
      _, _ -> snapshotWorkspace cwd absOut options warmOut.proj tick captured
    case mbSnapshot of
      Just entry ->
        Ref.modify_ (enforceLruCap daemonMaxWorkspaces <<< Map.insert bKey entry) st.cacheRef
      Nothing -> pure unit

resolveSocket :: Maybe String -> Effect String
resolveSocket = case _ of
  Just s | s /= "" -> pure s
  _ -> Host.defaultSocketPath

parseDaemonSubcommand :: Array String -> Either String { action :: String, socket :: Maybe String }
parseDaemonSubcommand args = case Array.uncons args of
  Nothing -> Left "missing daemon action (expected: start, stop, status)"
  Just { head: action, tail } -> do
    sock <- parseFlags 0 Nothing tail
    pure { action, socket: sock }
  where
  parseFlags i sock arr
    | i >= Array.length arr = Right sock
    | otherwise = case Array.index arr i of
        Nothing -> Right sock
        Just "--socket" -> case Array.index arr (i + 1) of
          Just v | v /= "" -> parseFlags (i + 2) (Just v) arr
          _ -> Left "Missing value for --socket"
        Just arg -> case String.stripPrefix (Pattern "--socket=") arg of
          Just v | v /= "" -> parseFlags (i + 1) (Just v) arr
          Just _ -> Left "Missing value for --socket"
          Nothing -> Left ("Unknown daemon option: " <> arg)

stripDaemonFlags :: Array String -> Array String
stripDaemonFlags args = go 0 []
  where
  n = Array.length args
  go i acc
    | i >= n = acc
    | otherwise = case Array.index args i of
        Nothing -> acc
        Just "--daemon" -> go (i + 1) acc
        Just "--no-daemon" -> go (i + 1) acc
        Just "--socket" -> go (i + 2) acc
        Just a
          | String.stripPrefix (Pattern "--socket=") a /= Nothing -> go (i + 1) acc
          | otherwise -> go (i + 1) (Array.snoc acc a)
