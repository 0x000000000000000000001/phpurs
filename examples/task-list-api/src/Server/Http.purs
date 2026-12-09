module Server.Http
  ( ServerConfig
  , readConfig
  , serve
  ) where

import Task.Types (AppUnit, Effect, HttpRequest, HttpResponse)

type ServerConfig =
  { host :: String
  , port :: Int
  , dbPath :: String
  }

foreign import readConfig :: AppUnit -> ServerConfig
foreign import serve :: String -> Int -> (HttpRequest -> HttpResponse) -> (AppUnit -> AppUnit) -> Effect AppUnit
