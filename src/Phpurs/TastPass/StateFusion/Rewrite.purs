-- | Apply a proven State chain: private scalar workers, guards, and call-site
-- | rewrites. Guard wrappers retain the `Int` check on `depth` while leaving
-- | the return type `Any`, because repeated PHP arithmetic can overflow to
-- | `float`.
module Phpurs.TastPass.StateFusion.Rewrite (fuseModule) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.Common.NeutralExpr
  ( int
  , integer
  , peel
  , require
  , scalarInput
  , typed
  )
import Phpurs.TastPass.Common.ScalarWorker (call, makeWorker)
import Phpurs.TastPass.Common.Scope (descendLocals)
import Phpurs.TastPass.Protocol (privateName, scanGroups)
import Phpurs.TastPass.StateFusion.Types (Builder, Layout, Locals, Result)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

-- The original builder checks its first Int argument at the PHP boundary.
-- Retain that check on the guard, but add no Int check to the state/result:
-- repeated arithmetic can produce a PHP float after overflow.
makeGuard :: Qualified Ident -> Qualified Ident -> Layout -> NeutralExpr
makeGuard builder worker layout = typed (Func [ Int, Int ] Any) $ NeutralExpr $ Abs
  (NEA.cons' (Tuple (Just (Ident "depth")) (Level 0)) [ Tuple (Just (Ident "state")) (Level 1) ])
  (NeutralExpr (Branch (NEA.singleton (Pair nonNegative (call worker depth state))) fallback))
  where
  depth = typed Int (NeutralExpr (Local (Just (Ident "depth")) (Level 0)))
  state = typed Int (NeutralExpr (Local (Just (Ident "state")) (Level 1)))
  nonNegative = typed Boolean (NeutralExpr (PrimOp (Op2 (OpIntOrd OpGte) depth (int 0))))
  -- A nested application is deliberately not a candidate on a later scan.
  original = NeutralExpr
    ( App (NeutralExpr (App (NeutralExpr (Var builder)) (NEA.singleton depth)))
        (NEA.singleton state)
    )
  fallback = NeutralExpr (Accessor original (GetProp layout.state))

type ScanState = { fuel :: Int, workers :: Set Ident, guards :: Set Ident }

type Candidate =
  { ident :: Ident, depth :: NeutralExpr, initial :: NeutralExpr, dynamic :: Boolean }

matchCandidate
  :: ModuleName -> Map Ident Builder -> Locals -> BackendSyntax NeutralExpr -> Maybe Candidate
matchCandidate moduleName builders available = case _ of
  Accessor result (GetProp key) -> case peel result of
    App callee args -> case peel callee, NEA.toArray args of
      Var (Qualified (Just mn) ident), [ depth, initial ] | mn == moduleName -> do
        builder <- Map.lookup ident builders
        require
          ( key == builder.layout.state && scalarInput available depth
              && scalarInput available initial
          )
        dynamic <- case integer depth of
          Just n -> false <$ require (n >= 0)
          Nothing -> Just true
        pure { ident, depth, initial, dynamic }
      _, _ -> Nothing
    _ -> Nothing
  _ -> Nothing

scan
  :: ModuleName
  -> String
  -> String
  -> Map Ident Builder
  -> Locals
  -> NeutralExpr
  -> State ScanState NeutralExpr
scan moduleName prefix guardPrefix builders available expr@(NeutralExpr syntax) = do
  state <- get
  if state.fuel <= 0 then pure expr
  else do
    modify_ (\s -> s { fuel = s.fuel - 1 })
    case matchCandidate moduleName builders available syntax of
      Just { ident, depth, initial, dynamic }
        | Set.member ident state.workers || Set.size state.workers < Budget.workerLimit -> do
            modify_
              ( \s -> s
                  { workers = Set.insert ident s.workers
                  , guards = if dynamic then Set.insert ident s.guards else s.guards
                  }
              )
            let family = if dynamic then guardPrefix else prefix
            pure
              ( typed Int
                  (call (Qualified (Just moduleName) (privateName family ident)) depth initial)
              )
      _ -> descendLocals (scan moduleName prefix guardPrefix builders) available syntax

fuseModule :: BackendModule -> Map Ident Builder -> Result
fuseModule mod builders =
  let
    prefix = freshPrefixFor "__phpurs_state_" mod
    guardPrefix = freshPrefixFor "__phpurs_runstate_" mod
    Tuple bindings selected = runState
      (scanGroups (scan mod.name prefix guardPrefix builders Set.empty) mod)
      { fuel: Budget.stateFuel, workers: Set.empty, guards: Set.empty }
  in
    if Set.isEmpty selected.workers then
      { module_: mod, privateNames: Set.empty, checkedDepths: Set.empty }
    else
      let
        renamed = privateName prefix
        guarded = privateName guardPrefix
        workers = A.mapMaybe
          ( \ident -> do
              builder <- Map.lookup ident builders
              let name = renamed ident
              pure
                { recursive: true
                , bindings:
                    [ Tuple name (makeWorker (Qualified (Just mod.name) name) builder.step) ]
                }
          )
          (Set.toUnfoldable selected.workers :: Array Ident)
        guards = A.mapMaybe
          ( \ident -> do
              builder <- Map.lookup ident builders
              pure
                { recursive: false
                , bindings:
                    [ Tuple (guarded ident)
                        ( makeGuard (Qualified (Just mod.name) ident)
                            (Qualified (Just mod.name) (renamed ident))
                            builder.layout
                        )
                    ]
                }
          )
          (Set.toUnfoldable selected.guards :: Array Ident)
      in
        { module_: mod { bindings = bindings <> workers <> guards }
        , privateNames:
            Set.union (Set.map renamed selected.workers) (Set.map guarded selected.guards)
        , checkedDepths: Set.map guarded selected.guards
        }
