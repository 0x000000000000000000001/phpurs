-- | Low-level host FFI for the opt-in persistent Unix-socket build daemon.
-- | Native Rust builds provide Unix domain sockets and detached startup;
-- | JS/Go and non-Unix builds report `isDaemonSupported = false` for transparent local fallback.
module Phpurs.Build.DaemonHost
  ( DaemonServer
  , DaemonConn
  , DaemonLatch
  , StartResult
  , StopResult
  , StatusResult
  , ClientBuildResult
  , BindServerResult
  , DaemonReq
  , CaptureResult
  , LatchResult
  , isDaemonSupported
  , daemonEnvEnabled
  , isInteractiveStderr
  , exitProcessArena
  , currentWorkingDir
  , defaultSocketPath
  , daemonStart
  , daemonStop
  , daemonStatus
  , daemonClientBuild
  , daemonBind
  , daemonAccept
  , daemonReplyStatus
  , daemonReplyStop
  , daemonReplyBuild
  , daemonCloseServer
  , runCapturedInDir
  , runDetached
  , newLatch
  , signalLatch
  , waitLatch
  , exitWithCode
  ) where

import Prelude

import Effect (Effect)

foreign import data DaemonServer :: Type
foreign import data DaemonConn :: Type
foreign import data DaemonLatch :: Type

type StartResult =
  { ok :: Boolean
  , alreadyRunning :: Boolean
  , message :: String
  }

type StopResult =
  { ok :: Boolean
  , wasRunning :: Boolean
  , message :: String
  }

type StatusResult =
  { running :: Boolean
  , message :: String
  }

type ClientBuildResult =
  { fallback :: Boolean
  , exitCode :: Int
  }

type BindServerResult =
  { ok :: Boolean
  , error :: String
  , server :: DaemonServer
  }

type DaemonReq =
  { kind :: String
  , cwd :: String
  , args :: Array String
  , conn :: DaemonConn
  }

type CaptureResult =
  { exitCode :: Int
  , stdout :: String
  , stderr :: String
  }

type LatchResult =
  { ok :: Boolean
  , error :: String
  }

foreign import isDaemonSupported :: Boolean
foreign import daemonEnvEnabled :: Effect Boolean
foreign import isInteractiveStderr :: Effect Boolean
foreign import exitProcessArena :: Effect Unit
foreign import currentWorkingDir :: Effect String
foreign import defaultSocketPath :: Effect String
foreign import daemonStart :: String -> Effect StartResult
foreign import daemonStop :: String -> Effect StopResult
foreign import daemonStatus :: String -> Effect StatusResult
foreign import daemonClientBuild :: String -> Array String -> Effect ClientBuildResult
foreign import daemonBind :: String -> Effect BindServerResult
foreign import daemonAccept :: DaemonServer -> Effect DaemonReq
foreign import daemonReplyStatus :: DaemonConn -> DaemonServer -> Int -> Effect Unit
foreign import daemonReplyStop :: DaemonConn -> Effect Unit
foreign import daemonReplyBuild :: DaemonConn -> Int -> String -> String -> Effect Unit
foreign import daemonCloseServer :: DaemonServer -> Effect Unit
foreign import runCapturedInDirImpl :: String -> (Unit -> Effect Int) -> Effect CaptureResult
foreign import runDetachedImpl :: (Unit -> Effect Unit) -> Effect Unit
foreign import newLatch :: Effect DaemonLatch
foreign import signalLatch :: DaemonLatch -> Boolean -> String -> Effect Unit
foreign import waitLatch :: DaemonLatch -> Effect LatchResult
foreign import exitWithCode :: Int -> Effect Unit

runCapturedInDir :: String -> (Unit -> Effect Int) -> Effect CaptureResult
runCapturedInDir = runCapturedInDirImpl

runDetached :: Effect Unit -> Effect Unit
runDetached eff = runDetachedImpl (\_ -> eff)
