-- | Fuse an immediately forced, closed chain into a scalar TCO worker. This is
-- deliberately narrower than a type-only escape analysis: a foreign callback
-- can observe the removed stack frames even with a Unit -> Int signature.
module Phpurs.TastPass.ThunkFusion (optimize, workerBudget) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.Common.NeutralExpr
  ( bounded
  , hasType
  , int
  , integer
  , local
  , peel
  , require
  , typed
  )
import Phpurs.TastPass.Common.ScalarWorker (Step, call, makeWorker)
import Phpurs.TastPass.Protocol (Result, privateName, scanGroups, smallModule, unchanged)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

nodeBudget :: Int
nodeBudget = Budget.proofNodes

workerBudget :: Int
workerBudget = Budget.workerLimit

thunkType :: ExprType
thunkType = Func [ Unit ] Int

paramsAndBody :: NeutralExpr -> { params :: Array Level, body :: NeutralExpr }
paramsAndBody expr = case peel expr of
  Abs args body ->
    let
      rest = paramsAndBody body
    in
      rest { params = map (\(Tuple _ level) -> level) (NEA.toArray args) <> rest.params }
  _ -> { params: [], body: expr }

-- Only the canonical pure Unit value is erased. An arbitrary Unit expression
-- could evaluate foreign code, throw, or inspect the surrounding stack.
pureUnit :: NeutralExpr -> Boolean
pureUnit expr = hasType Unit expr && case peel expr of
  Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> true
  _ -> false

isCall :: Qualified Ident -> NeutralExpr -> Maybe (Array NeutralExpr)
isCall name expr = case peel expr of
  App fn args -> case peel fn of
    Var actual | actual == name -> Just (NEA.toArray args)
    _ -> Nothing
  _ -> Nothing

-- Runtime arity is two; the third flattened TAST argument belongs to the
-- returned function. Both the signature and the actual binders are checked.
proveBuilder :: Qualified Ident -> NeutralExpr -> Maybe Step
proveBuilder name expr = do
  require (bounded nodeBudget expr)
  require (hasType (Func [ Int, thunkType, Unit ] Int) expr)
  let fn = paramsAndBody expr
  case fn.params, peel fn.body of
    [ depth, acc ], Branch branches fallback -> do
      require (depth /= acc && NEA.length branches == 1 && hasType thunkType fn.body)
      let Pair condition base = NEA.head branches
      case peel condition of
        PrimOp (Op2 (OpIntOrd OpEq) left right) -> do
          require (local depth left && integer right == Just 0)
        _ -> Nothing
      require (local acc base)
      args <- isCall name fallback
      case args of
        [ nextDepth, nextAcc ] -> do
          case peel nextDepth of
            PrimOp (Op2 (OpIntNum OpSubtract) left right) ->
              require (local depth left && integer right == Just 1)
            _ -> Nothing
          require (hasType thunkType nextAcc)
          let thunk = paramsAndBody nextAcc
          require
            ( A.length thunk.params == 1 && not (A.elem depth thunk.params) && not
                (A.elem acc thunk.params)
            )
          require (hasType Int thunk.body)
          case peel thunk.body of
            PrimOp (Op2 (OpIntNum op) forced amount) -> do
              require (op == OpAdd || op == OpSubtract || op == OpMultiply)
              case peel forced of
                App callee inputs -> require
                  (local acc callee && NEA.length inputs == 1 && pureUnit (NEA.head inputs))
                _ -> Nothing
              n <- integer amount
              pure { op, amount: n }
            _ -> Nothing
        _ -> Nothing
    _, _ -> Nothing

-- Only eager lexical bindings can be read before constructing the chain.
-- Recursive locals may still be uninitialized, even with an Int annotation.
type Locals = Set (Tuple (Maybe Ident) Level)

-- A literal or an already evaluated Int capture has no calls, exceptions or
-- stack observations. The thunk's own Unit parameter is never a scalar seed.
seedValue :: Locals -> NeutralExpr -> Maybe NeutralExpr
seedValue available expr = do
  require (hasType thunkType expr)
  let fn = paramsAndBody expr
  require (A.length fn.params == 1 && hasType Int fn.body)
  case peel fn.body of
    Lit (LitInt _) -> Just fn.body
    Local ident level -> fn.body <$ require
      (not (A.elem level fn.params) && Set.member (Tuple ident level) available)
    _ -> Nothing

-- Guard once at the consumer boundary, leaving the arithmetic worker intact.
-- The fallback still constructs the original lazy chain. Its seed only reads
-- the scalar passed by the selected consumer; unknown seeds never enter here.
-- Keep construction and force as nested applications: the scanner only fuses
-- flattened consumers, so rescanning cannot fuse the guard's own fallback.
makeGuard :: Qualified Ident -> Qualified Ident -> NeutralExpr
makeGuard builder worker = typed (Func [ Int, Int ] Int) $ NeutralExpr $ Abs
  (NEA.cons' (Tuple (Just (Ident "depth")) (Level 0)) [ Tuple (Just (Ident "seed")) (Level 1) ])
  body
  where
  body = typed Int $ NeutralExpr $ Branch
    (NEA.singleton (Pair nonNegative (typed Int (call worker depth seed))))
    ( typed Int
        (NeutralExpr (App (typed thunkType (call builder depth initial)) (NEA.singleton unitInput)))
    )
  depth = typed Int (NeutralExpr (Local (Just (Ident "depth")) (Level 0)))
  seed = typed Int (NeutralExpr (Local (Just (Ident "seed")) (Level 1)))
  nonNegative = typed Boolean (NeutralExpr (PrimOp (Op2 (OpIntOrd OpGte) depth (int 0))))
  initial = typed thunkType (NeutralExpr (Abs (NEA.singleton (Tuple Nothing (Level 2))) seed))
  unitInput = typed Unit
    (NeutralExpr (Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit"))))

type ScanState = { fuel :: Int, workers :: Set Ident, guards :: Set Ident }

type Candidate = { ident :: Ident, count :: NeutralExpr, seed :: NeutralExpr, dynamic :: Boolean }

matchCandidate
  :: ModuleName -> Map Ident Step -> Locals -> BackendSyntax NeutralExpr -> Maybe Candidate
matchCandidate moduleName builders available = case _ of
  App fn args -> case peel fn, NEA.toArray args of
    Var (Qualified (Just mn) ident), [ count, initial, input ] | mn == moduleName -> do
      _ <- Map.lookup ident builders
      require (hasType Int count && pureUnit input)
      dynamic <- case integer count of
        Just depth -> false <$ require (depth >= 0)
        -- Only read an already evaluated local. Expressions and foreign
        -- calls require a separate evaluation-order/purity proof.
        Nothing -> case peel count of
          Local _ _ -> Just true
          _ -> Nothing
      seed <- seedValue available initial
      pure { ident, count, seed, dynamic }
    _, _ -> Nothing
  _ -> Nothing

descendSyntax
  :: ModuleName
  -> String
  -> String
  -> Map Ident Step
  -> Locals
  -> BackendSyntax NeutralExpr
  -> State ScanState NeutralExpr
descendSyntax moduleName prefix guardPrefix builders available syntax =
  NeutralExpr <$> case syntax of
    Abs args body -> Abs args <$> recur (Set.union available (Set.fromFoldable args)) body
    UncurriedAbs args body -> UncurriedAbs args <$> recur
      (Set.union available (Set.fromFoldable args))
      body
    UncurriedEffectAbs args body -> UncurriedEffectAbs args <$> recur
      (Set.union available (Set.fromFoldable args))
      body
    Let ident level value body -> Let ident level <$> recur available value <*> recur
      (Set.insert (Tuple ident level) available)
      body
    EffectBind ident level value body -> EffectBind ident level <$> recur available value <*>
      recur (Set.insert (Tuple ident level) available) body
    LetRec level bindings body ->
      let
        outside = foldl (\s (Tuple ident _) -> Set.delete (Tuple (Just ident) level) s)
          available
          bindings
      in
        LetRec level <$> traverse (traverse (recur outside)) bindings <*> recur outside body
    _ -> traverse (recur available) syntax
  where
  recur = scan moduleName prefix guardPrefix builders

scan
  :: ModuleName
  -> String
  -> String
  -> Map Ident Step
  -> Locals
  -> NeutralExpr
  -> State ScanState NeutralExpr
scan moduleName prefix guardPrefix builders available expr@(NeutralExpr syntax) = do
  state <- get
  if state.fuel <= 0 then pure expr
  else do
    modify_ (\s -> s { fuel = s.fuel - 1 })
    case matchCandidate moduleName builders available syntax of
      Just { ident, count, seed, dynamic }
        | Set.member ident state.workers || Set.size state.workers < workerBudget -> do
            modify_
              ( \s -> s
                  { workers = Set.insert ident s.workers
                  , guards = if dynamic then Set.insert ident s.guards else s.guards
                  }
              )
            let selectedPrefix = if dynamic then guardPrefix else prefix
            pure
              ( typed Int
                  ( call (Qualified (Just moduleName) (Ident (selectedPrefix <> unwrap ident)))
                      count
                      seed
                  )
              )
      _ -> descendSyntax moduleName prefix guardPrefix builders available syntax

freshPrefix :: BackendModule -> String
freshPrefix = freshPrefixFor "__phpurs_fuse_"

optimize :: BackendModule -> Result
optimize mod
  | not (smallModule mod) = unchanged mod
  | otherwise =
      let
        builders = Map.fromFoldable
          ( A.mapMaybe
              ( \g -> case g.recursive, g.bindings of
                  true, [ Tuple ident expr ] -> Tuple ident <$> proveBuilder
                    (Qualified (Just mod.name) ident)
                    expr
                  _, _ -> Nothing
              )
              mod.bindings
          )
      in
        if Map.isEmpty builders then unchanged mod
        else fuseModule mod builders

fuseModule :: BackendModule -> Map Ident Step -> Result
fuseModule mod builders =
  let
    prefix = freshPrefix mod
    guardPrefix = freshPrefixFor "__phpurs_force_" mod
    Tuple bindings selected = runState
      (scanGroups (scan mod.name prefix guardPrefix builders Set.empty) mod)
      { fuel: Budget.stateFuel, workers: Set.empty, guards: Set.empty }
    renamed = privateName prefix
    copies = A.mapMaybe
      ( \ident -> do
          step <- Map.lookup ident builders
          let name = renamed ident
          pure
            { recursive: true
            , bindings: [ Tuple name (makeWorker (Qualified (Just mod.name) name) step) ]
            }
      )
      (Set.toUnfoldable selected.workers :: Array Ident)
    guarded = privateName guardPrefix
    guards = map
      ( \ident ->
          { recursive: false
          , bindings:
              [ Tuple (guarded ident)
                  ( makeGuard
                      (Qualified (Just mod.name) ident)
                      (Qualified (Just mod.name) (renamed ident))
                  )
              ]
          }
      )
      (Set.toUnfoldable selected.guards :: Array Ident)
  in
    { module_: mod { bindings = bindings <> copies <> guards }
    , privateNames: Set.union (Set.map renamed selected.workers) (Set.map guarded selected.guards)
    }
