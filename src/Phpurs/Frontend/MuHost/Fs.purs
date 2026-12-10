-- | Filesystem, glob expansion, console output and async writer FFI for MuHost.
module Phpurs.Frontend.MuHost.Fs
  ( FastSpagoResult
  , MuLock
  , enqueueOutputFile
  , expandGlobs
  , fileExists
  , flushAsyncOutputWriter
  , hasCorefnOutput
  , mkdirAll
  , newMuLock
  , printCompiledSummary
  , printErrLine
  , printLine
  , readTextFile
  , readTextFilesPar
  , saveFastSpagoScope
  , startAsyncOutputWriter
  , statFilesPar
  , tryFastSpagoScope
  , withMuLock
  , writeFilesPar
  , writeOutputsPar
  , writeTextFile
  ) where

import Prelude

import Effect (Effect)
import Mu.Api
  ( ReadFileItem
  , ReadResult
  , StatItem
  , WriteFileItem
  , WriteOutputItem
  , WriteResult
  )

foreign import data MuLock :: Type

type FastSpagoResult =
  { ok :: Boolean
  , files :: Array String
  , packageDirs :: Array String
  , censorWarnings :: Array String
  }

foreign import expandGlobs :: Array String -> Effect (Array String)
foreign import readTextFile :: String -> Effect ReadResult
foreign import readTextFilesPar :: Array String -> Effect (Array ReadFileItem)
foreign import statFilesPar :: Array String -> Effect (Array StatItem)
foreign import writeTextFile :: String -> String -> Effect WriteResult
foreign import writeFilesPar :: Array WriteFileItem -> Effect WriteResult
foreign import writeOutputsPar :: String -> Boolean -> Array WriteOutputItem -> Effect WriteResult
foreign import fileExists :: String -> Effect Boolean
foreign import hasCorefnOutput :: String -> Effect Boolean
foreign import mkdirAll :: String -> Effect WriteResult
foreign import printLine :: String -> Effect Unit
foreign import printErrLine :: String -> Effect Unit
foreign import printCompiledSummary :: String -> Boolean -> Array String -> Effect Unit
foreign import startAsyncOutputWriter :: String -> Effect Int
foreign import enqueueOutputFile :: Int -> String -> String -> String
foreign import flushAsyncOutputWriter :: forall a. a -> Effect WriteResult
foreign import tryFastSpagoScope
  :: String -> String -> String -> String -> String -> Boolean -> String -> Effect FastSpagoResult

foreign import saveFastSpagoScope
  :: String
  -> String
  -> String
  -> String
  -> Boolean
  -> String
  -> Array String
  -> Array String
  -> Array String
  -> Effect WriteResult

foreign import newMuLock :: Effect MuLock
foreign import withMuLockImpl :: forall a. MuLock -> (Unit -> Effect a) -> Effect a

withMuLock :: forall a. MuLock -> (Unit -> Effect a) -> Effect a
withMuLock = withMuLockImpl
