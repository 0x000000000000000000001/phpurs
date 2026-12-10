-- | Binary externs packfile and cold-cache storage FFI for MuHost.
module Phpurs.Frontend.MuHost.Pack
  ( packExistingKeys
  , readPackEntries
  , writeColdCache
  , writePackEntries
  ) where

import Effect (Effect)
import Mu.Api (ReadFileItem, WriteFileItem, WriteResult)

foreign import packExistingKeys :: String -> Effect (Array String)
foreign import readPackEntries :: String -> Array String -> Effect (Array ReadFileItem)
foreign import writePackEntries :: String -> Boolean -> Array WriteFileItem -> Effect WriteResult
foreign import writeColdCache
  :: String
  -> String
  -> Array String
  -> Array String
  -> Array String
  -> Array String
  -> Effect WriteResult
