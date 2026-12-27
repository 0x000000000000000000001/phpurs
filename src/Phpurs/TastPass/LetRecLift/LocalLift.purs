-- | Lambda-lifting for non-recursive local `Let`-bound lambdas whose uses are
-- | all saturated calls. Eliminates per-call PHP closure allocations for local
-- | helper functions (especially helpers captured by inner `LetRec` loops,
-- | which also shrinks those loops' free-variable sets and unlocks lifting).
module Phpurs.TastPass.LetRecLift.LocalLift (tryLiftLocal) where

import Prelude

import Control.Monad.State (State, get, modify_)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (Binder, distinct, peel)
import Phpurs.TastPass.Common.Scope (countLevel, maxBinderLevel, maxLevel, renameLevelWithIdent)
import Phpurs.TastPass.LetRecLift.Support
  ( LiftState
  , allCallsSaturated
  , allUncurriedCallsSaturated
  , anyCallShadows
  , buildFvMapping
  , collectFreeLocals
  , flattenWorker
  , rewriteWorkerCalls
  , sanitizeIdent
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

-- | Attempt to lift a non-recursive local `Let`-bound `Abs` or `UncurriedAbs`
-- | into a module-level `PhpPrivateFunction`, preserving `tailRecM` step
-- | bindings consumed by `EffectLoops.TailRec.tryTranslateTailRecLet`.
tryLiftLocal
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Maybe Ident
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> State LiftState NeutralExpr
tryLiftLocal liftExpr mbId lvl val body = case flattenWorker val of
  Nothing -> descendLet liftExpr mbId lvl val body
  Just { isUncurried, params: qs, body: fnBody } ->
    let
      arity = A.length qs
      uses = countLevel lvl body
      checkSat = if isUncurried then allUncurriedCallsSaturated else allCallsSaturated
      isTailRecStep =
        not isUncurried && arity == 1 && uses == 2 && startsWithEffectBind body
    in
      if uses == 0 then liftExpr body
      else if isTailRecStep then
        descendLet liftExpr mbId lvl val body
      else if not (checkSat lvl arity body) then
        descendLet liftExpr mbId lvl val body
      else
        liftLocalWorker liftExpr isUncurried mbId lvl val qs fnBody body

descendLet
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Maybe Ident
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> State LiftState NeutralExpr
descendLet liftExpr mbId lvl val body = do
  val' <- liftExpr val
  body' <- liftExpr body
  pure (NeutralExpr (Let mbId lvl val' body'))

startsWithEffectBind :: NeutralExpr -> Boolean
startsWithEffectBind expr = case peel expr of
  EffectBind _ _ _ _ -> true
  _ -> false

liftLocalWorker
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Boolean
  -> Maybe Ident
  -> Level
  -> NeutralExpr
  -> Array Binder
  -> NeutralExpr
  -> NeutralExpr
  -> State LiftState NeutralExpr
liftLocalWorker liftExpr isUncurried mbId lvl val qs fnBody body =
  let
    arity = A.length qs
    paramLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) qs)
    rawFvs = collectFreeLocals paramLvls fnBody
    fvLevels = map (\(Tuple _ l) -> l) rawFvs
    fvLevelSet = Set.fromFoldable fvLevels
  in
    if
      not (distinct fvLevels)
        || A.length rawFvs > Budget.letRecLiftMaxFvs
        || A.length rawFvs + arity > Budget.letRecLiftMaxParams
        || anyCallShadows lvl fvLevelSet body then
      descendLet liftExpr mbId lvl val body
    else
      emitLocalWorker liftExpr isUncurried mbId lvl val qs fnBody body rawFvs

emitLocalWorker
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Boolean
  -> Maybe Ident
  -> Level
  -> NeutralExpr
  -> Array Binder
  -> NeutralExpr
  -> NeutralExpr
  -> Array Binder
  -> State LiftState NeutralExpr
emitLocalWorker liftExpr isUncurried mbId lvl val qs fnBody body rawFvs = do
  st <- get
  let arity = A.length qs
  let workerIdx = st.nextWorker
  let baseName = fromMaybe "fn" (map unwrap mbId)
  let workerIdent = Ident (st.prefix <> show workerIdx <> "_" <> sanitizeIdent baseName)
  let workerVar = NeutralExpr (Var (Qualified (Just st.modName) workerIdent))
  let
    freshBase =
      max (unwrap lvl) (max (maxBinderLevel qs) (max (maxLevel fnBody) (maxLevel body))) + 1
  let fvMapping = buildFvMapping freshBase rawFvs
  let fvBinders = map (\m -> Tuple m.newId m.newLvl) fvMapping
  let fvCallSiteRefs = map (\m -> NeutralExpr (Local m.oldMb m.oldLvl)) fvMapping
  let
    renamedBody = foldl
      (\b m -> renameLevelWithIdent m.oldLvl m.newId m.newLvl b)
      fnBody
      fvMapping
  let newBodyRaw = rewriteWorkerCalls isUncurried lvl arity workerVar fvCallSiteRefs body
  case NEA.fromArray (fvBinders <> qs) of
    Just allParams -> do
      modify_ \s ->
        s { nextWorker = workerIdx + 1, privateNames = Set.insert workerIdent s.privateNames }
      workerBody <- liftExpr renamedBody
      let workerExpr = NeutralExpr (Abs allParams workerBody)
      let workerGroup = { recursive: false, bindings: [ Tuple workerIdent workerExpr ] }
      modify_ \s -> s { liftedGroups = A.snoc s.liftedGroups workerGroup }
      liftExpr newBodyRaw
    Nothing -> descendLet liftExpr mbId lvl val body
