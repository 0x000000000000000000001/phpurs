-- | General local-list pipeline deforestation and progression-sieve fusion:
-- | 1. Fuses `fold (optional revFilter (range lo hi))` over any local 2-ctor
-- |    singly-linked list ADT into a zero-allocation scalar TCO loop.
-- | 2. Fuses `sum (sieve (range lo hi))` into a guarded packed-array marker.
module Phpurs.TastPass.ListFusion
  ( ListFusionResult
  , optimize
  , workerBudget
  ) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, directExactArityOffset)
import Phpurs.TastPass.Common.Names (freshPrefixFor)
import Phpurs.TastPass.Common.NeutralExpr (peel, require, typed)
import Phpurs.TastPass.ListFusion.Emit
  ( makeFilteredLoopWorker
  , makeRangeLoopWorker
  , makeSieveGuardExpr
  , makeSievePhpWorker
  )
import Phpurs.TastPass.ListFusion.Layout
  ( Binder
  , FoldCombiner(..)
  , ListLayout
  , TopFoldProof
  , collectApp
  , discoverLayouts
  , isNilExpr
  , matchCombiner
  , mentionsLevel
  , proveTopFold
  , scalarInput
  )
import Phpurs.TastPass.ListFusion.Recognize
  ( DirectFoldProof
  , FilterProof
  , RangeProof
  , proveDirectFold
  , proveFilter
  , proveRange
  , proveSieve
  )
import Phpurs.TastPass.Protocol (privateName, scanGroups, smallModule)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

type ListFusionResult =
  { module_ :: BackendModule
  , privateNames :: Set Ident
  , phpWorkers :: Array PhpDecl
  , phpArities :: Map String Int
  }

workerBudget :: Int
workerBudget = Budget.workerLimit

type Env =
  { modName :: ModuleName
  , layouts :: Array ListLayout
  , topFolds :: Map Ident TopFoldProof
  , topSieves :: Map Ident ListLayout
  , locals :: Set Binder
  , ranges :: Map Level RangeProof
  , filters :: Map Level FilterProof
  , folds :: Map Level DirectFoldProof
  }

type LoopWorker = { name :: Ident, body :: NeutralExpr }

type ScanState =
  { fuel :: Int
  , nextLoop :: Int
  , loopWorkers :: Array LoopWorker
  , sieveWorker :: Maybe Ident
  }

peelLocalLetRecs :: Env -> NeutralExpr -> Tuple Env NeutralExpr
peelLocalLetRecs env expr = case peel expr of
  LetRec l binds body -> case NEA.toArray binds of
    [ Tuple _ fnExpr ] -> peelLocalLetRecs (classifyLetRec env l fnExpr) body
    _ -> Tuple env expr
  _ -> Tuple env expr

matchRangeCall :: Env -> NeutralExpr -> Maybe { proof :: RangeProof, hiExpr :: NeutralExpr }
matchRangeCall env0 expr0 =
  let
    Tuple env expr = peelLocalLetRecs env0 expr0
    call = collectApp expr
  in
    case peel call.fn, call.args of
      Local _ l, [ a0, a1 ] -> do
        proof <- Map.lookup l env.ranges
        let Tuple hiExpr nilArg = if proof.currFirst then Tuple a0 a1 else Tuple a1 a0
        require (isNilExpr proof.layout nilArg)
        require (scalarInput env.locals proof.loExpr && scalarInput env.locals hiExpr)
        pure { proof, hiExpr }
      _, _ -> Nothing

matchRevFilterCall
  :: Env
  -> NeutralExpr
  -> Maybe { filter :: FilterProof, range :: RangeProof, hiExpr :: NeutralExpr }
matchRevFilterCall env0 expr0 =
  let
    Tuple env expr = peelLocalLetRecs env0 expr0
    call = collectApp expr
  in
    case peel call.fn, call.args of
      Local _ l, [ a0, a1 ] -> do
        fp <- Map.lookup l env.filters
        require (not fp.stable)
        let Tuple listArg nilArg = if fp.listFirst then Tuple a0 a1 else Tuple a1 a0
        require (isNilExpr fp.layout nilArg)
        { proof: rp, hiExpr } <- matchRangeCall env listArg
        require (rp.layout.cons == fp.layout.cons)
        pure { filter: fp, range: rp, hiExpr }
      _, _ -> Nothing

matchFoldCall
  :: Env
  -> NeutralExpr
  -> Maybe
       { layout :: ListLayout
       , combiner :: FoldCombiner
       , seed :: NeutralExpr
       , listExpr :: NeutralExpr
       }
matchFoldCall env expr =
  let
    call = collectApp expr
  in
    case peel call.fn, call.args of
      Var (Qualified (Just mn) ident), [ cb, seed, listExpr ] | mn == env.modName -> do
        tf <- Map.lookup ident env.topFolds
        combiner <- matchCombiner cb
        require (scalarInput env.locals seed)
        pure { layout: tf.layout, combiner, seed, listExpr }
      Local _ l, [ a0, a1 ] -> do
        df <- Map.lookup l env.folds
        let Tuple listExpr seed = if df.listFirst then Tuple a0 a1 else Tuple a1 a0
        require (scalarInput env.locals seed)
        let
          combiner = FoldCombiner
            { accLvl: df.accLvl
            , elemLvl: df.elemLvl
            , stepBody: df.stepBody
            , isPureIntAdd: df.isPureIntAdd
            }
        pure { layout: df.layout, combiner, seed, listExpr }
      _, _ -> Nothing

matchSievePipeline
  :: Env
  -> NeutralExpr
  -> Maybe { loExpr :: NeutralExpr, hiExpr :: NeutralExpr, seed :: NeutralExpr }
matchSievePipeline env0 expr = do
  fc <- matchFoldCall env0 expr
  let FoldCombiner comb = fc.combiner
  require comb.isPureIntAdd
  let Tuple env listExpr = peelLocalLetRecs env0 fc.listExpr
  let sieveCall = collectApp listExpr
  case peel sieveCall.fn, sieveCall.args of
    Var (Qualified (Just mn) sIdent), [ rangeArg ] | mn == env.modName -> do
      sLayout <- Map.lookup sIdent env.topSieves
      require (sLayout.cons == fc.layout.cons)
      { proof: rp, hiExpr } <- matchRangeCall env rangeArg
      require (rp.layout.cons == fc.layout.cons)
      pure { loExpr: rp.loExpr, hiExpr, seed: fc.seed }
    _, _ -> Nothing

scan :: String -> Ident -> Env -> NeutralExpr -> State ScanState NeutralExpr
scan loopPrefix sieveIdent env expr@(NeutralExpr syntax) = do
  st <- get
  if st.fuel <= 0 then pure expr
  else do
    modify_ (\s -> s { fuel = s.fuel - 1 })
    if isAlreadyGuardedSieve env.modName expr then pure expr
    else case matchSievePipeline env expr of
      Just s -> do
        modify_ (\cur -> cur { sieveWorker = Just sieveIdent })
        pure
          ( makeSieveGuardExpr (Qualified (Just env.modName) sieveIdent) s.loExpr s.hiExpr s.seed
              expr
          )
      Nothing -> case tryFuseListPipeline env expr of
        Just { worker, callExpr } | A.length st.loopWorkers < workerBudget -> do
          let idx = st.nextLoop
          let wName = privateName loopPrefix (Ident (show idx))
          modify_
            ( \cur -> cur
                { nextLoop = idx + 1
                , loopWorkers = A.snoc cur.loopWorkers { name: wName, body: worker wName }
                }
            )
          pure (callExpr wName)
        _ -> descend loopPrefix sieveIdent env syntax

isAlreadyGuardedSieve :: ModuleName -> NeutralExpr -> Boolean
isAlreadyGuardedSieve mn expr = case peel expr of
  Branch branches _ | NEA.length branches == 1 ->
    let
      Pair _ arm = NEA.head branches
      call = collectApp arm
    in
      case peel call.fn of
        Var (Qualified (Just qm) qi) ->
          qm == mn && isJust (String.stripPrefix (Pattern "__phpurs_sieve_") (unwrap qi))
        _ -> false
  _ -> false

tryFuseListPipeline
  :: Env
  -> NeutralExpr
  -> Maybe { worker :: Ident -> NeutralExpr, callExpr :: Ident -> NeutralExpr }
tryFuseListPipeline env expr = do
  fc <- matchFoldCall env expr
  let FoldCombiner comb = fc.combiner
  case matchRevFilterCall env fc.listExpr of
    Just { filter, range, hiExpr } | range.layout.cons == fc.layout.cons ->
      Just
        { worker: \wName -> makeFilteredLoopWorker (Qualified (Just env.modName) wName)
            filter.elemLvl
            filter.predExpr
            comb.accLvl
            comb.elemLvl
            comb.stepBody
        , callExpr: \wName -> typed Int
            ( NeutralExpr
                ( App (NeutralExpr (Var (Qualified (Just env.modName) wName)))
                    (NEA.cons' range.loExpr [ hiExpr, fc.seed ])
                )
            )
        }
    _ -> case matchRangeCall env fc.listExpr of
      Just { proof: range, hiExpr } | range.layout.cons == fc.layout.cons ->
        Just
          { worker: \wName -> makeRangeLoopWorker (Qualified (Just env.modName) wName)
              comb.accLvl
              comb.elemLvl
              comb.stepBody
          , callExpr: \wName -> typed Int
              ( NeutralExpr
                  ( App (NeutralExpr (Var (Qualified (Just env.modName) wName)))
                      (NEA.cons' hiExpr [ range.loExpr, fc.seed ])
                  )
              )
          }
      _ -> Nothing

descend :: String -> Ident -> Env -> BackendSyntax NeutralExpr -> State ScanState NeutralExpr
descend loopPrefix sieveIdent env syntax = case syntax of
  Abs args body -> NeutralExpr <<< Abs args <$> recur (addLocals (NEA.toArray args) env) body
  UncurriedAbs args body -> NeutralExpr <<< UncurriedAbs args <$> recur (addLocals args env) body
  UncurriedEffectAbs args body -> NeutralExpr <<< UncurriedEffectAbs args <$> recur
    (addLocals args env)
    body
  Let ident l value body -> do
    value' <- recur env value
    body' <- recur (addLocals [ Tuple ident l ] env) body
    pure (NeutralExpr (Let ident l value' body'))
  EffectBind ident l value body -> do
    value' <- recur env value
    body' <- recur (addLocals [ Tuple ident l ] env) body
    pure (NeutralExpr (EffectBind ident l value' body'))
  LetRec l bindings body -> descendLetRec loopPrefix sieveIdent env l bindings body
  _ -> NeutralExpr <$> traverse (recur env) syntax
  where
  recur = scan loopPrefix sieveIdent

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
      }
  bindings' <- traverse (traverse (scan loopPrefix sieveIdent outside)) bindings
  let
    bodyEnv = case NEA.toArray bindings' of
      [ Tuple _ fnExpr ] -> classifyLetRec outside l fnExpr
      _ -> outside
  body' <- scan loopPrefix sieveIdent bodyEnv body
  if not (mentionsLevel l body') then pure body'
  else pure (NeutralExpr (LetRec l bindings' body'))

classifyLetRec :: Env -> Level -> NeutralExpr -> Env
classifyLetRec env l fnExpr = case proveRange env.layouts l fnExpr of
  Just rp -> env { ranges = Map.insert l rp env.ranges }
  Nothing -> case proveFilter env.layouts Set.empty l fnExpr of
    Just fp -> env { filters = Map.insert l fp env.filters }
    Nothing -> case proveDirectFold env.layouts l fnExpr of
      Just df -> env { folds = Map.insert l df env.folds }
      Nothing -> env

optimize :: BackendModule -> ListFusionResult
optimize mod
  | not (smallModule mod) || A.length mod.dataDecls > Budget.dataDecls = emptyResult mod
  | otherwise =
      let
        layouts = discoverLayouts mod
      in
        if A.null layouts then emptyResult mod
        else runFusion mod layouts

emptyResult :: BackendModule -> ListFusionResult
emptyResult mod = { module_: mod, privateNames: Set.empty, phpWorkers: [], phpArities: Map.empty }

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
    loopPrefix = freshPrefixFor "__phpurs_lf_" mod
    sieveIdent = Ident (freshPrefixFor "__phpurs_sieve_" mod <> "0")
    env0 =
      { modName: mod.name
      , layouts
      , topFolds
      , topSieves
      , locals: Set.empty
      , ranges: Map.empty
      , filters: Map.empty
      , folds: Map.empty
      }
    Tuple bindings final = runState (scanGroups (scan loopPrefix sieveIdent env0) mod)
      { fuel: Budget.stateFuel, nextLoop: 0, loopWorkers: [], sieveWorker: Nothing }
    loopGroups = map (\w -> { recursive: true, bindings: [ Tuple w.name w.body ] })
      final.loopWorkers
    modPrefix = String.joinWith "_" (String.split (Pattern ".") (unwrap mod.name)) <> "_"
    Tuple phpWorkers phpArities = case final.sieveWorker of
      Nothing -> Tuple [] Map.empty
      Just sId ->
        let
          fullName = modPrefix <> unwrap sId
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
