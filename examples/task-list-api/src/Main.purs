module Main (main) where

import Server.Http (readConfig, serve)
import Task.Router (handleRequest)
import Task.Store (closeStore, openStore)
import Task.Types (AppUnit, Effect, appUnit)

main :: Effect AppUnit
main =
  let
    cfg = readConfig appUnit
    store = openStore cfg.dbPath
  in
    serve cfg.host cfg.port (handleRequest store) (\_ -> closeStore store)
