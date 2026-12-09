-- | Foreground source-file watcher for `--watch` (works on JS and Go hosts).
module Phpurs.Build.Watch
  ( waitForSourceChange
  ) where

import Effect.Aff (Aff)
import Effect.Aff.Compat (EffectFnAff, fromEffectFnAff)

foreign import waitForSourceChangeImpl :: Array String -> Int -> EffectFnAff Boolean

-- | Block in the foreground until any watched file changes (returns `true`)
-- | or `SIGINT`/`SIGTERM` is received (returns `false`). Zero background daemon.
waitForSourceChange :: Array String -> Int -> Aff Boolean
waitForSourceChange paths pollMs = fromEffectFnAff (waitForSourceChangeImpl paths pollMs)
