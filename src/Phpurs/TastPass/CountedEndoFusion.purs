-- | Fuse closed iterated endofunction composition chains (e.g. Church-style
-- | builders and additive/multiplicative compositions applied to pure scalar
-- | `Int -> Int` callbacks) into guarded counted TCO loops. Falls back to the
-- | original closure chain on negative depths or count overflow.
module Phpurs.TastPass.CountedEndoFusion
  ( EndoResult
  , optimize
  , workerBudget
  , module Emit
  ) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.Common.NeutralExpr (bounded, hasType, int, integer, peel, require, typed)
import Phpurs.TastPass.CountedEndoFusion.Discover
  ( Binder
  , Context
  , callArgs
  , discoverProducers
  , level
  , oneAbs
  , sameModuleVar
  , unary
  )
import Phpurs.TastPass.CountedEndoFusion.Emit (CountExpr(..), maxSafeInput) as Emit
import Phpurs.TastPass.CountedEndoFusion.Emit (CountExpr, makeGuard, makeWorker, maxSafeInput)
import Phpurs.TastPass.Protocol (privateName, scanGroups, smallModule)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), Literal(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendSyntax(..)
  , Level(..)
  )

type EndoResult =
  { module_ :: BackendModule
  , privateNames :: Set Ident
  , checkedDepths :: Set Ident
  }

workerBudget :: Int
workerBudget = Budget.workerLimit

type Locals = Set Binder

-- | Extract a closed pure `Int -> Int` callback body (using only its own
-- | parameter, Int literals, and `+`, `-`, `*`) rewritten to bind `Level 1`.
pureEndoBody :: NeutralExpr -> Maybe NeutralExpr
pureEndoBody expr = do
  require (bounded 32 expr && hasType unary expr)
  fn <- oneAbs expr
  require (hasType Int fn.body)
  rewrite (level fn.binder) fn.body
  where
  valueRef = typed Int (NeutralExpr (Local (Just (Ident "value")) (Level 1)))
  rewrite paramLvl e = case peel e of
    Local _ l | l == paramLvl -> Just valueRef
    Lit (LitInt k) -> Just (int k)
    PrimOp (Op2 (OpIntNum op) a b)
      | op == OpAdd || op == OpSubtract || op == OpMultiply -> do
          a' <- rewrite paramLvl a
          b' <- rewrite paramLvl b
          pure (typed Int (NeutralExpr (PrimOp (Op2 (OpIntNum op) a' b'))))
    _ -> Nothing

scalarInput :: Locals -> NeutralExpr -> Boolean
scalarInput available e = hasType Int e && case peel e of
  Local ident l -> Set.member (Tuple ident l) available
  Lit _ -> integer e /= Nothing
  _ -> false

type Site =
  { workerName :: Ident
  , guardName :: Ident
  , origProd :: Ident
  , countExpr :: CountExpr
  , maxN :: Int
  , stepBody :: NeutralExpr
  }

type ScanState = { fuel :: Int, nextSite :: Int, sites :: Array Site }

scan
  :: Context
  -> String
  -> String
  -> Map Ident CountExpr
  -> Locals
  -> NeutralExpr
  -> State ScanState NeutralExpr
scan ctx wPrefix gPrefix producers available expr@(NeutralExpr syntax) = do
  st <- get
  if st.fuel <= 0 then pure expr
  else do
    modify_ (\s -> s { fuel = s.fuel - 1 })
    case matchSite ctx producers available expr of
      Just m | A.length st.sites < workerBudget -> do
        let
          idx = st.nextSite
          wName = privateName wPrefix (Ident (show idx))
          gName = privateName gPrefix (Ident (show idx))
          site =
            { workerName: wName
            , guardName: gName
            , origProd: m.prodName
            , countExpr: m.countExpr
            , maxN: m.maxN
            , stepBody: m.stepBody
            }
        modify_ (\s -> s { nextSite = idx + 1, sites = A.snoc s.sites site })
        pure
          ( typed Int
              ( NeutralExpr
                  ( App (NeutralExpr (Var (Qualified (Just ctx.name) gName)))
                      (NEA.cons' m.count [ m.seed ])
                  )
              )
          )
      _ -> descend ctx wPrefix gPrefix producers available syntax

matchSite
  :: Context
  -> Map Ident CountExpr
  -> Locals
  -> NeutralExpr
  -> Maybe
       { prodName :: Ident
       , countExpr :: CountExpr
       , maxN :: Int
       , count :: NeutralExpr
       , seed :: NeutralExpr
       , stepBody :: NeutralExpr
       }
matchSite ctx producers available expr = do
  require (hasType Int expr)
  c <- callArgs expr
  prodName <- sameModuleVar ctx c.fn
  countExpr <- Map.lookup prodName producers
  let maxN = maxSafeInput countExpr
  require (maxN >= 0)
  case c.args of
    [ count, cbExpr, seed ] -> do
      require (scalarInput available count && scalarInput available seed)
      stepBody <- pureEndoBody cbExpr
      pure { prodName, countExpr, maxN, count, seed, stepBody }
    _ -> Nothing

descend
  :: Context
  -> String
  -> String
  -> Map Ident CountExpr
  -> Locals
  -> BackendSyntax NeutralExpr
  -> State ScanState NeutralExpr
descend ctx wPrefix gPrefix producers available syntax = NeutralExpr <$> case syntax of
  Abs args body -> Abs args <$> recur (Set.union available (Set.fromFoldable args)) body
  UncurriedAbs args body -> UncurriedAbs args <$> recur
    (Set.union available (Set.fromFoldable args))
    body
  UncurriedEffectAbs args body -> UncurriedEffectAbs args <$> recur
    (Set.union available (Set.fromFoldable args))
    body
  Let ident l value body -> Let ident l <$> recur available value <*> recur
    (Set.insert (Tuple ident l) available)
    body
  EffectBind ident l value body -> EffectBind ident l <$> recur available value <*> recur
    (Set.insert (Tuple ident l) available)
    body
  LetRec l bindings body ->
    let
      outside = foldl (\s (Tuple ident _) -> Set.delete (Tuple (Just ident) l) s) available
        bindings
    in
      LetRec l <$> traverse (traverse (recur outside)) bindings <*> recur outside body
  _ -> traverse (recur available) syntax
  where
  recur = scan ctx wPrefix gPrefix producers

optimize :: BackendModule -> EndoResult
optimize mod
  | not (smallModule mod) = { module_: mod, privateNames: Set.empty, checkedDepths: Set.empty }
  | otherwise =
      let
        ctx = { name: mod.name, originals: Map.fromFoldable (A.concatMap _.bindings mod.bindings) }
        producers = discoverProducers ctx mod
      in
        if Map.isEmpty producers then
          { module_: mod, privateNames: Set.empty, checkedDepths: Set.empty }
        else emitModule mod ctx producers

emitModule :: BackendModule -> Context -> Map Ident CountExpr -> EndoResult
emitModule mod ctx producers =
  let
    wPrefix = freshPrefixFor "__phpurs_endo_w_" mod
    gPrefix = freshPrefixFor "__phpurs_endo_g_" mod
    Tuple bindings final = runState
      (scanGroups (scan ctx wPrefix gPrefix producers Set.empty) mod)
      { fuel: Budget.stateFuel, nextSite: 0, sites: [] }
    workers = map
      ( \s ->
          { recursive: true
          , bindings:
              [ Tuple s.workerName
                  (makeWorker (Qualified (Just mod.name) s.workerName) s.stepBody)
              ]
          }
      )
      final.sites
    guards = map
      ( \s ->
          { recursive: false
          , bindings:
              [ Tuple s.guardName
                  ( makeGuard
                      (Qualified (Just mod.name) s.origProd)
                      (Qualified (Just mod.name) s.workerName)
                      s.countExpr
                      s.maxN
                      s.stepBody
                  )
              ]
          }
      )
      final.sites
    wNames = Set.fromFoldable (map _.workerName final.sites)
    gNames = Set.fromFoldable (map _.guardName final.sites)
  in
    if A.null final.sites then
      { module_: mod, privateNames: Set.empty, checkedDepths: Set.empty }
    else
      { module_: mod { bindings = bindings <> workers <> guards }
      , privateNames: Set.union wNames gNames
      , checkedDepths: gNames
      }
