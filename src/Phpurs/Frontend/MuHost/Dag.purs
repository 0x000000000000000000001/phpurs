-- | Parallel DAG scheduling, topological planning and hashing FFI for MuHost.
module Phpurs.Frontend.MuHost.Dag
  ( buildDagPlan
  , computeAncestors
  , parMap
  , runDag
  , sha256Hex
  , enableBatchMode
  ) where

import Prelude
import Effect (Effect)
import Mu.Api (DagPlan)

foreign import sha256Hex :: String -> String
foreign import parMap :: forall a b. (a -> b) -> Array a -> Array b
foreign import runDag
  :: forall env res
   . Int
  -> Array Int
  -> Array Int
  -> Array Int
  -> env
  -> (env -> Int -> res)
  -> (res -> env -> env)
  -> (res -> Boolean)
  -> Array res

foreign import buildDagPlan :: Array String -> Array String -> DagPlan
foreign import computeAncestors :: Array Int -> Array Int -> Array Int -> Array Boolean
foreign import enableBatchMode :: Effect Unit
