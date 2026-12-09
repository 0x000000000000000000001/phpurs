module Task.Types
  ( Effect
  , Task
  , HttpRequest
  , HttpResponse
  , Route(..)
  , MaybeInt(..)
  , MaybeTask(..)
  , AppUnit(..)
  , appUnit
  ) where

foreign import data Effect :: Type -> Type

data AppUnit = AppUnit

appUnit :: AppUnit
appUnit = AppUnit

type Task =
  { id :: Int
  , title :: String
  , done :: Boolean
  }

type HttpRequest =
  { method :: String
  , path :: String
  , body :: String
  }

type HttpResponse =
  { status :: Int
  , contentType :: String
  , body :: String
  }

data Route
  = RouteHealth
  | RouteListTasks
  | RouteCreateTask
  | RouteMarkDone Int
  | RouteDeleteTask Int
  | RouteNotFound

data MaybeInt
  = NoInt
  | JustInt Int

data MaybeTask
  = NoTask
  | JustTask Task
