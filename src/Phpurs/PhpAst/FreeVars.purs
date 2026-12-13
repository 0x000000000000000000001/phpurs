-- | Reuse exact scope-aware results for immutable TcoExpr nodes. Renaming and
-- | capture-by-reference decisions remain local to each translation context.
module Phpurs.PhpAst.FreeVars (freeVars, newFreeVars) where

import Prelude

import Data.Set (Set)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (freeVarsWith)

foreign import memoizeFreeVars
  :: forall a b
   . ((a -> b) -> a -> b)
  -> (a -> b)

foreign import newFreeVarsImpl
  :: forall a b
   . ((a -> b) -> a -> b)
  -> Unit
  -> (a -> b)

-- | Create a fresh per-binding-group memoized free-variable lookup so nested
-- | closures reuse child results in O(1) without sharing mutable state across
-- | concurrent worker goroutines.
newFreeVars :: Unit -> TcoExpr -> Set String
newFreeVars = newFreeVarsImpl freeVarsWith

freeVars :: TcoExpr -> Set String
freeVars = memoizeFreeVars freeVarsWith
