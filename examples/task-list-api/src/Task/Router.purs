module Task.Router
  ( matchRoute
  , handleRequest
  ) where

import Task.Store (Store, createTask, deleteTask, listTasks, markTaskDone)
import Task.Types (HttpRequest, HttpResponse, MaybeInt(..), MaybeTask(..), Route(..), Task)

foreign import eqStr :: String -> String -> Boolean
foreign import parseTaskPath :: String -> (Int -> MaybeInt) -> MaybeInt -> { kind :: String, id :: MaybeInt }
foreign import parseCreateTitle :: String -> { ok :: Boolean, title :: String, error :: String }
foreign import encodeTaskJson :: Task -> String
foreign import encodeTasksJson :: Array Task -> String
foreign import encodeErrorJson :: String -> String

jsonResponse :: Int -> String -> HttpResponse
jsonResponse status body =
  { status
  , contentType: "application/json"
  , body
  }

matchRoute :: String -> String -> Route
matchRoute method path =
  if eqStr method "GET" then
    if eqStr path "/health" then RouteHealth
    else if eqStr path "/tasks" then RouteListTasks
    else RouteNotFound
  else if eqStr method "POST" then
    if eqStr path "/tasks" then RouteCreateTask
    else RouteNotFound
  else if eqStr method "PATCH" then
    let parsed = parseTaskPath path JustInt NoInt
    in case parsed.id of
      JustInt taskId ->
        if eqStr parsed.kind "done" then RouteMarkDone taskId else RouteNotFound
      NoInt -> RouteNotFound
  else if eqStr method "DELETE" then
    let parsed = parseTaskPath path JustInt NoInt
    in case parsed.id of
      JustInt taskId ->
        if eqStr parsed.kind "item" then RouteDeleteTask taskId else RouteNotFound
      NoInt -> RouteNotFound
  else
    RouteNotFound

handleRequest :: Store -> HttpRequest -> HttpResponse
handleRequest store req = case matchRoute req.method req.path of
  RouteHealth ->
    jsonResponse 200 "{\"status\":\"ok\"}"
  RouteListTasks ->
    jsonResponse 200 (encodeTasksJson (listTasks store))
  RouteCreateTask ->
    let parsed = parseCreateTitle req.body
    in if parsed.ok then
      jsonResponse 201 (encodeTaskJson (createTask store parsed.title))
    else
      jsonResponse 400 (encodeErrorJson parsed.error)
  RouteMarkDone taskId ->
    case markTaskDone store taskId of
      JustTask task -> jsonResponse 200 (encodeTaskJson task)
      NoTask -> jsonResponse 404 (encodeErrorJson "task not found")
  RouteDeleteTask taskId ->
    if deleteTask store taskId then
      { status: 204, contentType: "application/json", body: "" }
    else
      jsonResponse 404 (encodeErrorJson "task not found")
  RouteNotFound ->
    jsonResponse 404 (encodeErrorJson "not found")
