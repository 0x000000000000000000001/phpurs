module Task.Store
  ( Store
  , openStore
  , closeStore
  , listTasks
  , createTask
  , markTaskDone
  , deleteTask
  ) where

import Task.Types (AppUnit, MaybeTask(..), Task)

foreign import data Store :: Type

foreign import openStore :: String -> Store
foreign import closeStore :: Store -> AppUnit
foreign import listTasks :: Store -> Array Task
foreign import createTask :: Store -> String -> Task
foreign import markTaskDoneImpl :: Store -> Int -> (Task -> MaybeTask) -> MaybeTask -> MaybeTask
foreign import deleteTask :: Store -> Int -> Boolean

markTaskDone :: Store -> Int -> MaybeTask
markTaskDone store taskId = markTaskDoneImpl store taskId JustTask NoTask
