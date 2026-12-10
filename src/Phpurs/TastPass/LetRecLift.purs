-- | General `LetRec` unwrapping, top-level eta-expansion, single-property
-- | hoisting, and top-down singleton + mutual local lambda-lifting on `NeutralExpr`.
-- |
-- | 1. Top-level `f = let rec go = \qs -> body in go` becomes a direct top-level
-- |    recursive function (eliminating `_closure` globals and IIFEs).
-- | 2. Top-level `f ps = [cheap pure lets / pure Abs LetRecs] in (go | \qs -> body)`
-- |    is eta-expanded to arity `|ps| + |qs|`, eliminating per-call closure
-- |    allocation (and cyclic `use (&$go)` GC cycles) in `Data.Map.Internal`,
-- |    `Data.Set`, `Data.List.sortBy`, etc.
-- | 3. Free variables accessed only via a single constant record property inside
-- |    a recursive worker (e.g. `dict.compare`) are hoisted once before recursion.
-- | 4. Non-escaping local recursive `LetRec` groups (both singleton and mutual
-- |    2..6-binding groups like `Data.List.sortBy`'s `descending`/`ascending`/
-- |    `sequences`, lifted top-down so outer workers become top-level `Var`s
-- |    before lifting inner workers like `merge`/`mergePairs`) are lifted to
-- |    module-level `PhpPrivateFunction` workers, except immediate single-use
-- |    self-TCO loops which `Statements.purs` inlines directly into `goto` loops.
module Phpurs.TastPass.LetRecLift (optimize) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all)
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.LetRecLift.DictLift (liftDictMethods)
import Phpurs.TastPass.LetRecLift.EtaExpand
  ( floatBranchEffectDefer
  , tryEtaExpandTopLetRec
  , tryUnwrapTopLetRec
  )
import Phpurs.TastPass.LetRecLift.MutualLift (tryLiftMutual)
import Phpurs.TastPass.LetRecLift.SingleLift (tryLiftSingleton)
import Phpurs.TastPass.LetRecLift.Support
  ( LiftState
  , collectFlatApps
  , descendLetRec
  , flattenAbs
  , isCheapPure
  , maxLevel
  , peel
  , peelOuterTyped
  , rewrapOuterTyped
  )
import Phpurs.TastPass.Protocol (Result)
import PureScript.Backend.Optimizer.Convert (BackendBindingGroup, BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))

optimize :: BackendModule -> Result
optimize inputMod =
  let
    prefix = freshPrefixFor "__phpurs_lift_" inputMod
    mod = liftDictMethods prefix inputMod
    initState =
      { modName: mod.name
      , prefix
      , nextWorker: 0
      , liftedGroups: []
      , privateNames: Set.empty
      }
    Tuple newGroups st = runState (processGroups mod.bindings) initState
  in
    { module_: mod { bindings = A.concat newGroups }
    , privateNames: st.privateNames
    }

processGroups
  :: Array (BackendBindingGroup Ident NeutralExpr)
  -> State LiftState (Array (Array (BackendBindingGroup Ident NeutralExpr)))
processGroups = traverse processGroup

processGroup
  :: BackendBindingGroup Ident NeutralExpr
  -> State LiftState (Array (BackendBindingGroup Ident NeutralExpr))
processGroup group = do
  st <- get
  let modName = st.modName
  let canSplit = not group.recursive || A.length group.bindings == 1
  if canSplit then do
    pieces <- traverse (processSingleBinding modName group.recursive) group.bindings
    pure (A.concat pieces)
  else do
    rewritten <- traverse
      (\(Tuple ident expr) -> Tuple ident <<< floatBranchEffectDefer <$> liftExpr expr)
      group.bindings
    lifted <- takeLiftedGroups
    pure (lifted <> [ group { bindings = rewritten } ])

processSingleBinding
  :: ModuleName
  -> Boolean
  -> Tuple Ident NeutralExpr
  -> State LiftState (Array (BackendBindingGroup Ident NeutralExpr))
processSingleBinding modName wasRec (Tuple ident expr) = do
  let
    Tuple nowRec unwrapped = case tryUnwrapTopLetRec modName ident expr of
      Just e -> Tuple true e
      Nothing -> Tuple wasRec (tryEtaPartialTopLetRec (tryEtaExpandTopLetRec expr))
  liftedExpr <- liftExpr unwrapped
  lifted <- takeLiftedGroups
  pure (lifted <> [ { recursive: nowRec, bindings: [ Tuple ident liftedExpr ] } ])

tryEtaPartialTopLetRec :: NeutralExpr -> NeutralExpr
tryEtaPartialTopLetRec expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case peel core of
      LetRec goLvl binds retExpr
        | [ Tuple _ goVal ] <- NEA.toArray binds
        , Just { params: goPs } <- flattenAbs goVal ->
            let
              Tuple retHead retArgs = collectFlatApps retExpr
              nGiven = A.length retArgs
              nTotal = A.length goPs
            in
              case peel retHead of
                Local _ retLvl
                  | retLvl == goLvl
                  , nGiven > 0
                  , nGiven < nTotal
                  , all isCheapPure retArgs ->
                      let
                        base = maxLevel core + 1
                        freshPs = A.mapWithIndex
                          ( \i (Tuple mbId _) ->
                              Tuple
                                ( case mbId of
                                    Just nm -> Just nm
                                    Nothing -> Just (Ident ("__eta_" <> show i))
                                )
                                (Level (base + i))
                          )
                          (A.drop nGiven goPs)
                        freshRefs = map (\(Tuple mbId lvl) -> NeutralExpr (Local mbId lvl)) freshPs
                      in
                        case NEA.fromArray freshPs, NEA.fromArray (retArgs <> freshRefs) of
                          Just nePs, Just fullArgs ->
                            let
                              newBody = NeutralExpr
                                (LetRec goLvl binds (NeutralExpr (App retHead fullArgs)))
                            in
                              rewrapOuterTyped outerTys (NeutralExpr (Abs nePs newBody))
                          _, _ -> expr
                _ -> expr
      _ -> expr

takeLiftedGroups :: State LiftState (Array (BackendBindingGroup Ident NeutralExpr))
takeLiftedGroups = do
  st <- get
  if A.null st.liftedGroups then pure []
  else do
    modify_ (_ { liftedGroups = [] })
    pure
      ( map
          ( \g -> g
              { bindings = map (\(Tuple i e) -> Tuple i (floatBranchEffectDefer e)) g.bindings }
          )
          st.liftedGroups
      )

-- | Top-down `LetRec` lifting so outer workers become top-level `Var`s before
-- | inner nested `LetRec`s are analyzed (e.g. `merge` lifts before `mergePairs`,
-- | so `mergePairs` no longer captures `merge` as a local closure variable).
liftExpr :: NeutralExpr -> State LiftState NeutralExpr
liftExpr (NeutralExpr syntax) = case syntax of
  LetRec goLvl binds recBody ->
    case NEA.toArray binds of
      [ Tuple goIdent goVal ] ->
        tryLiftSingleton liftExpr goLvl goIdent goVal binds recBody
      bindsArr | A.length bindsArr >= 2 && A.length bindsArr <= 6 ->
        tryLiftMutual liftExpr goLvl bindsArr binds recBody
      _ -> descendLetRec liftExpr goLvl binds recBody
  other -> NeutralExpr <$> traverse liftExpr other
