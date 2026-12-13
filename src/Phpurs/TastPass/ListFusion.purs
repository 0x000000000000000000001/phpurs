-- | General local-list pipeline deforestation, progression-sieve fusion, and
-- | `Data.Array.rangeImpl` fold fusion:
-- | 1. Fuses `fold (optional revFilter (range lo hi))` over any local 2-ctor
-- |    singly-linked list ADT into a zero-allocation scalar TCO loop.
-- | 2. Fuses `sum (sieve (range lo hi))` into a guarded packed-array marker.
-- | 3. Fuses `foldlArray` over `filterImpl` / `rangeImpl` (`ArrayRange`).
module Phpurs.TastPass.ListFusion
  ( ListFusionResult
  , optimize
  ) where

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
import Phpurs.PhpAst (PhpDecl, directExactArityOffset)
import Phpurs.TastPass.Common.Names (freshPrefixFor, modPrefix)
import Phpurs.TastPass.Common.NeutralExpr (Binder)
import Phpurs.TastPass.Common.Scope (countLevel)
import Phpurs.TastPass.ListFusion.ArrayRange (isAlreadyGuardedWorker, tryFuseArrayRange)
import Phpurs.TastPass.ListFusion.Emit (makeSieveGuardExpr, makeSievePhpWorker)
import Phpurs.TastPass.ListFusion.Layout
  ( ListLayout
  , discoverLayouts
  , loopFamily
  , proveTopFold
  , sieveFamily
  )
import Phpurs.TastPass.ListFusion.Match
  ( Env
  , classifyLet
  , classifyLetRec
  , matchSievePipeline
  , tryFuseListPipeline
  )
import Phpurs.TastPass.ListFusion.Sieve (proveSieve)
import Phpurs.TastPass.Protocol (privateName, scanGroups, smallModule)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

type ListFusionResult =
  { module_ :: BackendModule
  , privateNames :: Set Ident
  , phpWorkers :: Array PhpDecl
  , phpArities :: Map String Int
  }

type LoopWorker = { name :: Ident, body :: NeutralExpr }

type ScanState =
  { fuel :: Int
  , nextLoop :: Int
  , loopWorkers :: Array LoopWorker
  , sieveWorker :: Maybe Ident
  }

scan :: String -> Ident -> Env -> NeutralExpr -> State ScanState NeutralExpr
scan loopPrefix sieveIdent env expr@(NeutralExpr syntax) = do
  st <- get
  if st.fuel <= 0 then pure expr
  else do
    modify_ (\s -> s { fuel = s.fuel - 1 })
    if isAlreadyGuardedWorker env.modName expr then pure expr
    else case matchSievePipeline env expr of
      Just s -> do
        modify_ (\cur -> cur { sieveWorker = Just sieveIdent })
        pure
          ( makeSieveGuardExpr (Qualified (Just env.modName) sieveIdent) s.loExpr s.hiExpr s.seed
              expr
          )
      Nothing -> case tryFuseListPipeline env expr of
        Just r | A.length st.loopWorkers < Budget.workerLimit ->
          emitLoopWorker loopPrefix r.worker r.callExpr
        _ -> case tryFuseArrayRange env.modName env.locals expr of
          Just r | A.length st.loopWorkers < Budget.workerLimit ->
            emitLoopWorker loopPrefix r.worker r.callExpr
          _ -> descend loopPrefix sieveIdent env syntax

emitLoopWorker
  :: String -> (Ident -> NeutralExpr) -> (Ident -> NeutralExpr) -> State ScanState NeutralExpr
emitLoopWorker loopPrefix worker callExpr = do
  st <- get
  let wName = privateName loopPrefix (Ident (show st.nextLoop))
  modify_
    ( \c -> c
        { nextLoop = c.nextLoop + 1
        , loopWorkers = A.snoc c.loopWorkers { name: wName, body: worker wName }
        }
    )
  pure (callExpr wName)

descend :: String -> Ident -> Env -> BackendSyntax NeutralExpr -> State ScanState NeutralExpr
descend loopPrefix sieveIdent env syntax = case syntax of
  Abs args body -> NeutralExpr <<< Abs args <$> recur (addLocals (NEA.toArray args) env) body
  UncurriedAbs args body -> NeutralExpr <<< UncurriedAbs args <$> recur (addLocals args env) body
  UncurriedEffectAbs args body ->
    NeutralExpr <<< UncurriedEffectAbs args <$> recur (addLocals args env) body
  Let ident l value body -> do
    value' <- recur env value
    let
      Tuple tracked bodyEnv = classifyLet (addLocals [ Tuple ident l ] env) l value'
    body' <- recur bodyEnv body
    if tracked then pure (sinkTrackedLet env.modName ident l value' body')
    else pure (NeutralExpr (Let ident l value' body'))
  EffectBind ident l value body -> do
    value' <- recur env value
    body' <- recur (addLocals [ Tuple ident l ] env) body
    pure (NeutralExpr (EffectBind ident l value' body'))
  LetRec l bindings body -> descendLetRec loopPrefix sieveIdent env l bindings body
  _ -> NeutralExpr <$> traverse (recur env) syntax
  where
  recur = scan loopPrefix sieveIdent

-- | Drop a dead tracked range/sieve `Let` binding, or sink it into the
-- | fallback arm of a guarded worker so the fast path never builds the list.
sinkTrackedLet
  :: ModuleName -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
sinkTrackedLet modName ident l value' body' =
  if countLevel l body' == 0 then body'
  else if isAlreadyGuardedWorker modName body' then sinkIntoGuard body'
  else NeutralExpr (Let ident l value' body')
  where
  sinkIntoGuard (NeutralExpr syn) = case syn of
    Typed ty inner -> NeutralExpr (Typed ty (sinkIntoGuard inner))
    Branch pairs fallback
      | NEA.all (\(Pair c b) -> countLevel l c == 0 && countLevel l b == 0) pairs ->
          NeutralExpr (Branch pairs (NeutralExpr (Let ident l value' fallback)))
    _ -> NeutralExpr (Let ident l value' (NeutralExpr syn))

addLocals :: Array Binder -> Env -> Env
addLocals bs env =
  let
    lvls = map (\(Tuple _ l) -> l) bs
  in
    env
      { locals = Set.union env.locals (Set.fromFoldable bs)
      , ranges = foldl (flip Map.delete) env.ranges lvls
      , filters = foldl (flip Map.delete) env.filters lvls
      , folds = foldl (flip Map.delete) env.folds lvls
      , rangeVals = foldl (flip Map.delete) env.rangeVals lvls
      , sieveVals = foldl (flip Map.delete) env.sieveVals lvls
      }

descendLetRec
  :: String
  -> Ident
  -> Env
  -> Level
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> State ScanState NeutralExpr
descendLetRec loopPrefix sieveIdent env l bindings body = do
  let
    outside = env
      { locals = foldl (\s (Tuple id _) -> Set.delete (Tuple (Just id) l) s) env.locals bindings
      , ranges = Map.delete l env.ranges
      , filters = Map.delete l env.filters
      , folds = Map.delete l env.folds
      , rangeVals = Map.delete l env.rangeVals
      , sieveVals = Map.delete l env.sieveVals
      }
  bindings' <- traverse (traverse (scan loopPrefix sieveIdent outside)) bindings
  let
    bodyEnv = case NEA.toArray bindings' of
      [ Tuple _ fnExpr ] -> classifyLetRec outside l fnExpr
      _ -> outside
  body' <- scan loopPrefix sieveIdent bodyEnv body
  -- Drop dead local `LetRec` bindings left behind after fusing their consumer.
  if countLevel l body' == 0 then pure body'
  else pure (NeutralExpr (LetRec l bindings' body'))

optimize :: BackendModule -> ListFusionResult
optimize mod
  | not (smallModule mod) || A.length mod.dataDecls > Budget.dataDecls = emptyResult mod
  | otherwise = runFusion mod (discoverLayouts mod)

emptyResult :: BackendModule -> ListFusionResult
emptyResult mod = { module_: mod, privateNames: Set.empty, phpWorkers: [], phpArities: Map.empty }

-- | Scan the module even when `layouts` is empty because `ArrayRange` fuses
-- | `Data.Array.rangeImpl` pipelines without local list `DataDecl`s.
runFusion :: BackendModule -> Array ListLayout -> ListFusionResult
runFusion mod layouts =
  let
    topFolds = Map.fromFoldable
      ( A.mapMaybe
          ( \g -> case g.recursive, g.bindings of
              true, [ Tuple ident expr ] -> Tuple ident <$> proveTopFold mod.name layouts ident expr
              _, _ -> Nothing
          )
          mod.bindings
      )
    topSieves = Map.fromFoldable
      ( A.mapMaybe
          ( \g -> case g.recursive, g.bindings of
              true, [ Tuple ident expr ] -> Tuple ident <$> proveSieve mod.name layouts ident expr
              _, _ -> Nothing
          )
          mod.bindings
      )
    loopPrefix = freshPrefixFor loopFamily mod
    sieveIdent = Ident (freshPrefixFor sieveFamily mod <> "0")
    env0 =
      { modName: mod.name
      , layouts
      , topFolds
      , topSieves
      , locals: Set.empty
      , ranges: Map.empty
      , filters: Map.empty
      , folds: Map.empty
      , rangeVals: Map.empty
      , sieveVals: Map.empty
      }
    Tuple bindings final = runState (scanGroups (scan loopPrefix sieveIdent env0) mod)
      { fuel: Budget.stateFuel, nextLoop: 0, loopWorkers: [], sieveWorker: Nothing }
    loopGroups = map (\w -> { recursive: true, bindings: [ Tuple w.name w.body ] })
      final.loopWorkers
    -- Negative arity offset encodes a direct PHP function with exact arity 3
    -- (see `Phpurs.PhpAst.directExactArityOffset`).
    Tuple phpWorkers phpArities = case final.sieveWorker of
      Nothing -> Tuple [] Map.empty
      Just sId ->
        let
          fullName = modPrefix mod.name <> unwrap sId
        in
          Tuple [ makeSievePhpWorker fullName ]
            (Map.singleton fullName (-3 - directExactArityOffset))
  in
    if A.null final.loopWorkers && A.null phpWorkers then emptyResult mod
    else
      { module_: mod { bindings = bindings <> loopGroups }
      , privateNames: Set.fromFoldable (map _.name final.loopWorkers)
      , phpWorkers
      , phpArities
      }
