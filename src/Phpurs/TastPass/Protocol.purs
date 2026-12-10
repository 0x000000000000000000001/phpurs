-- | Shared protocol for local optimization passes: a pure `BackendModule`
-- | rewrite that also reports the private names it introduced. Each pass keeps
-- | its own proofs and budgets; this module owns the scaffolding they repeat.
module Phpurs.TastPass.Protocol
  ( Result
  , unchanged
  , smallModule
  , scanGroups
  , scanGroupsWithin
  , privateName
  ) where

import Prelude

import Control.Monad.State (State)
import Data.Array as A
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (bounded)
import PureScript.Backend.Optimizer.Convert (BackendBindingGroup, BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr)

type Result = { module_ :: BackendModule, privateNames :: Set Ident }

unchanged :: BackendModule -> Result
unchanged mod = { module_: mod, privateNames: Set.empty }

-- | Whether the local passes may scan this module. Passes with extra limits
-- | (data declarations, constructor widths) compose their own guard with this.
smallModule :: BackendModule -> Boolean
smallModule mod =
  A.length mod.bindings <= Budget.moduleBindings
    && A.all (\group -> A.length group.bindings <= Budget.groupBindings) mod.bindings

-- | Apply a stateful expression rewrite to every binding in the module.
-- | Expressions above `Budget.scanNodes` are left untouched.
scanGroups
  :: forall s
   . (NeutralExpr -> State s NeutralExpr)
  -> BackendModule
  -> State s (Array (BackendBindingGroup Ident NeutralExpr))
scanGroups = scanGroupsWithin (bounded Budget.scanNodes)

-- | Like `scanGroups`, with a pass-specific eligibility predicate. Passes that
-- | count nodes differently keep their own gate without duplicating the walk.
scanGroupsWithin
  :: forall s
   . (NeutralExpr -> Boolean)
  -> (NeutralExpr -> State s NeutralExpr)
  -> BackendModule
  -> State s (Array (BackendBindingGroup Ident NeutralExpr))
scanGroupsWithin within scan mod = traverse scanGroup mod.bindings
  where
  scanGroup group = do
    bindings <- traverse scanBinding group.bindings
    pure group { bindings = bindings }

  scanBinding (Tuple name expr) = Tuple name <$> scanExpr expr

  scanExpr expr
    | within expr = scan expr
    | otherwise = pure expr

privateName :: String -> Ident -> Ident
privateName prefix name = Ident (prefix <> unwrap name)
