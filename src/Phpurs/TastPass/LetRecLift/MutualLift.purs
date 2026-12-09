-- | Lambda-lifting for mutually recursive local `LetRec` binding groups of
-- | 2..6 saturated workers.
module Phpurs.TastPass.LetRecLift.MutualLift (tryLiftMutual) where

import Prelude

import Control.Monad.State (State, get, modify_)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.LetRecLift.Support
  ( Binder
  , LiftState
  , anyCallShadows
  , buildFvMapping
  , collectFlatApps
  , collectFreeLocals
  , dedupBinders
  , descendLetRec
  , flattenWorker
  , mapNonShadowed
  , maxLevel
  , peel
  , renameLevelWithIdent
  , sanitizeIdent
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

type ParsedMutual =
  { ident :: Ident
  , isUncurried :: Boolean
  , params :: Array Binder
  , arity :: Int
  , body :: NeutralExpr
  }

-- | Lift a mutually recursive `LetRec` group of 2..6 `Abs` or `UncurriedAbs` bindings
-- | when every reference to any member across the group and `recBody` is a saturated call.
tryLiftMutual
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Level
  -> Array (Tuple Ident NeutralExpr)
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> State LiftState NeutralExpr
tryLiftMutual liftExpr goLvl bindsArr binds recBody =
  case parseMutualBindings bindsArr of
    Nothing -> descendLetRec liftExpr goLvl binds recBody
    Just parsed ->
      let
        arityMap = Map.fromFoldable
          (map (\p -> Tuple p.ident { arity: p.arity, isUncurried: p.isUncurried }) parsed)
        allSaturated =
          all (\p -> allMutualCallsSaturated goLvl arityMap p.body) parsed
            && allMutualCallsSaturated goLvl arityMap recBody
      in
        if not allSaturated then descendLetRec liftExpr goLvl binds recBody
        else
          let
            rawFvs = collectMutualFreeLocals goLvl parsed
            fvLevels = map (\(Tuple _ l) -> l) rawFvs
            distinctFvLevels = A.length (A.nub fvLevels) == A.length fvLevels
            fvLevelSet = Set.fromFoldable fvLevels
            maxArity = foldl (\m p -> max m p.arity) 0 parsed
            shadowed =
              any (\p -> anyCallShadows goLvl fvLevelSet p.body) parsed
                || anyCallShadows goLvl fvLevelSet recBody
          in
            if
              not distinctFvLevels
                || A.length rawFvs > Budget.letRecLiftMaxFvs
                || A.length rawFvs + maxArity > Budget.letRecLiftMaxParams
                || shadowed then
              descendLetRec liftExpr goLvl binds recBody
            else
              emitMutualWorkers liftExpr goLvl parsed rawFvs recBody

parseMutualBindings :: Array (Tuple Ident NeutralExpr) -> Maybe (Array ParsedMutual)
parseMutualBindings arr = go arr []
  where
  go xs acc = case A.uncons xs of
    Nothing -> Just acc
    Just { head: Tuple id val, tail } -> case flattenWorker val of
      Just { isUncurried, params, body } | not (A.null params) ->
        go tail (A.snoc acc { ident: id, isUncurried, params, arity: A.length params, body })
      _ -> Nothing

collectMutualFreeLocals :: Level -> Array ParsedMutual -> Array Binder
collectMutualFreeLocals goLvl parsed = dedupBinders
  ( A.concatMap
      ( \p ->
          let
            pLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) p.params)
          in
            collectFreeLocals (Set.insert goLvl pLvls) p.body
      )
      parsed
  )

type MutualWorkerEntry =
  { orig :: ParsedMutual
  , workerIdent :: Ident
  , workerVar :: NeutralExpr
  }

buildMutualWorkerEntries :: LiftState -> Int -> Array ParsedMutual -> Array MutualWorkerEntry
buildMutualWorkerEntries st startIdx = A.mapWithIndex \i p ->
  let
    wId = Ident (st.prefix <> show (startIdx + i) <> "_" <> sanitizeIdent (unwrap p.ident))
  in
    { orig: p
    , workerIdent: wId
    , workerVar: NeutralExpr (Var (Qualified (Just st.modName) wId))
    }

emitMutualWorkers
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Level
  -> Array ParsedMutual
  -> Array Binder
  -> NeutralExpr
  -> State LiftState NeutralExpr
emitMutualWorkers liftExpr goLvl parsed rawFvs recBody = do
  st <- get
  let startIdx = st.nextWorker
  let
    freshBase = max (foldl (\m p -> max m (maxLevel p.body)) 0 parsed) (maxLevel recBody) + 1
    fvMapping = buildFvMapping freshBase rawFvs
    fvBinders = map (\m -> Tuple m.newId m.newLvl) fvMapping
    fvWorkerRefs = map (\m -> NeutralExpr (Local m.newId m.newLvl)) fvMapping
    fvCallSiteRefs = map (\m -> NeutralExpr (Local m.oldMb m.oldLvl)) fvMapping
    workerEntries = buildMutualWorkerEntries st startIdx parsed
    workerMap = Map.fromFoldable
      ( map
          ( \w -> Tuple w.orig.ident
              { var: w.workerVar, arity: w.orig.arity, isUncurried: w.orig.isUncurried }
          )
          workerEntries
      )
  modify_ \s ->
    s
      { nextWorker = startIdx + A.length workerEntries
      , privateNames = foldl (\ps w -> Set.insert w.workerIdent ps) s.privateNames workerEntries
      }
  liftedBindings <- traverse
    ( \w -> do
        let
          renamed = foldl (\b m -> renameLevelWithIdent m.oldLvl m.newId m.newLvl b) w.orig.body
            fvMapping
          rewritten = rewriteMutualCalls goLvl workerMap fvWorkerRefs renamed
        liftedBody <- liftExpr rewritten
        case NEA.fromArray (fvBinders <> w.orig.params) of
          Just allParams -> pure (Tuple w.workerIdent (NeutralExpr (Abs allParams liftedBody)))
          Nothing -> pure (Tuple w.workerIdent liftedBody)
    )
    workerEntries
  modify_ \s -> s
    { liftedGroups = A.snoc s.liftedGroups { recursive: true, bindings: liftedBindings } }
  liftExpr (rewriteMutualCalls goLvl workerMap fvCallSiteRefs recBody)

allMutualCallsSaturated
  :: Level -> Map Ident { arity :: Int, isUncurried :: Boolean } -> NeutralExpr -> Boolean
allMutualCallsSaturated target arityMap = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local (Just id) l | l == target ->
            case Map.lookup id arityMap of
              Just entry | not entry.isUncurried -> A.length allArgs == entry.arity && all go
                allArgs
              _ -> false
          _ -> go head && all go allArgs
    UncurriedApp fn args ->
      case peel fn of
        Local (Just id) l | l == target ->
          case Map.lookup id arityMap of
            Just entry | entry.isUncurried -> A.length args == entry.arity && all go args
            _ -> false
        _ -> go fn && all go args
    Let _ l val body -> go val && (l == target || go body)
    EffectBind _ l val body -> go val && (l == target || go body)
    Abs params body ->
      A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || go body
    UncurriedAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    UncurriedEffectAbs params body ->
      A.any (\(Tuple _ l) -> l == target) params || go body
    LetRec l binds body ->
      l == target || (all (\(Tuple _ v) -> go v) (NEA.toArray binds) && go body)
    other -> foldl (\acc child -> acc && go child) true other

rewriteMutualCalls
  :: Level
  -> Map Ident { var :: NeutralExpr, arity :: Int, isUncurried :: Boolean }
  -> Array NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
rewriteMutualCalls target workerMap extraArgs = go
  where
  go expr@(NeutralExpr syntax) = case syntax of
    App _ _ ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        case peel head of
          Local (Just id) l
            | l == target
            , Just entry <- Map.lookup id workerMap
            , not entry.isUncurried
            , A.length allArgs == entry.arity ->
                case NEA.fromArray (extraArgs <> map go allArgs) of
                  Just neArgs -> NeutralExpr (App entry.var neArgs)
                  Nothing -> NeutralExpr (map go syntax)
          _ -> NeutralExpr (map go syntax)
    UncurriedApp fn args ->
      case peel fn of
        Local (Just id) l
          | l == target
          , Just entry <- Map.lookup id workerMap
          , entry.isUncurried
          , A.length args == entry.arity ->
              case NEA.fromArray (extraArgs <> map go args) of
                Just neArgs -> NeutralExpr (App entry.var neArgs)
                Nothing -> NeutralExpr (map go syntax)
        _ -> NeutralExpr (map go syntax)
    other -> mapNonShadowed target go other
