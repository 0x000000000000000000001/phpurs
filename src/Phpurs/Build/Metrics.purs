-- | Measure named build phases and return the measured result.
module Phpurs.Build.Metrics (measure, measureWith) where

import Prelude

import Data.Either (Either(..), either)
import Data.Int as Int
import Effect (Effect)
import Effect.Aff (Aff, attempt, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console

-- Milliseconds from a monotonic clock; only the clock is host-specific.
foreign import now :: Effect Number

-- Delay construction of the action until after the first clock read.
-- Nested phases are included in the outer total; they are not additive to it.
measure :: forall a. String -> (Unit -> Aff a) -> Aff a
measure = measureWith false

measureWith :: forall a. Boolean -> String -> (Unit -> Aff a) -> Aff a
measureWith quiet label action = do
  started <- liftEffect now
  result <- attempt (pure unit >>= action)
  ended <- liftEffect now
  let
    status = case result of
      Left _ -> " (failed)"
      Right _ -> ""
  when (not quiet)
    $ liftEffect
    $ Console.error
    $ "[phpurs] " <> label <> ": "
        <> show (Int.round (ended - started))
        <> " ms"
        <> status
  either throwError pure result
