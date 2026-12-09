-- | Lambda-lifting for singleton local recursive `LetRec` bindings, preserving
-- | immediate single-use self-TCO loops for inline `goto` lowering.
module Phpurs.TastPass.LetRecLift.SingleLift (tryLiftSingleton) where

import Prelude

import Control.Monad.State (State, get, modify_)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.LetRecLift.PropHoist (hoistSinglePropFvs)
import Phpurs.TastPass.LetRecLift.Support
  ( Binder
  , LetFrame
  , LiftState
  , allCallsSaturated
  , anyCallShadows
  , buildFvMapping
  , collectFlatApps
  , collectFreeLocals
  , countLevel
  , descendLetRec
  , flattenWorker
  , mapNonShadowed
  , maxLevel
  , peel
  , renameLevelWithIdent
  , rewrapLetFrames
  , sanitizeIdent
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

tryLiftSingleton
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Level
  -> Ident
  -> NeutralExpr
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> State LiftState NeutralExpr
tryLiftSingleton liftExpr goLvl goIdent goVal binds recBody = case flattenWorker goVal of
  Nothing -> descendLetRec liftExpr goLvl binds recBody
  Just { isUncurried, params: qs, body: goBody } ->
    let
      arity = A.length qs
      recUses = countLevel goLvl recBody
      selfUses = countLevel goLvl goBody
      checkSat = if isUncurried then allUncurriedCallsSaturated else allCallsSaturated
    in
      if recUses == 0 then liftExpr recBody
      else if selfUses == 0 then descendLetRec liftExpr goLvl binds recBody
      else if not (checkSat goLvl arity goBody && checkSat goLvl arity recBody) then
        descendLetRec liftExpr goLvl binds recBody
      else do
        let
          uncondCall = isDirectWorkerCallTo isUncurried goLvl arity recBody
          Tuple propFrames goBodyProp =
            if uncondCall then hoistSinglePropFvs goLvl qs goBody recBody
            else Tuple [] goBody
        if not isUncurried && isImmediateSingleUseTco goLvl arity goBodyProp recBody then
          keepSingleUseTco liftExpr goLvl goIdent binds qs goBodyProp recBody propFrames
        else
          liftSingletonWorker liftExpr isUncurried goLvl goIdent binds qs goBodyProp recBody
            propFrames

keepSingleUseTco
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Level
  -> Ident
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> Array Binder
  -> NeutralExpr
  -> NeutralExpr
  -> Array LetFrame
  -> State LiftState NeutralExpr
keepSingleUseTco liftExpr goLvl goIdent binds qs goBodyProp recBody propFrames = do
  goBody' <- liftExpr goBodyProp
  recBody' <- liftExpr recBody
  case NEA.fromArray qs of
    Just neQs ->
      let
        newVal = NeutralExpr (Abs neQs goBody')
        newLetRec = NeutralExpr
          (LetRec goLvl (NEA.singleton (Tuple goIdent newVal)) recBody')
      in
        pure (rewrapLetFrames propFrames newLetRec)
    Nothing -> descendLetRec liftExpr goLvl binds recBody

liftSingletonWorker
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Boolean
  -> Level
  -> Ident
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> Array Binder
  -> NeutralExpr
  -> NeutralExpr
  -> Array LetFrame
  -> State LiftState NeutralExpr
liftSingletonWorker liftExpr isUncurried goLvl goIdent binds qs goBodyProp recBody propFrames =
  let
    arity = A.length qs
    paramLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) qs)
    rawFvs = collectFreeLocals (Set.insert goLvl paramLvls) goBodyProp
    fvLevels = map (\(Tuple _ l) -> l) rawFvs
    distinctFvLevels = A.length (A.nub fvLevels) == A.length fvLevels
    fvLevelSet = Set.fromFoldable fvLevels
  in
    if
      not distinctFvLevels
        || A.length rawFvs > Budget.letRecLiftMaxFvs
        || A.length rawFvs + arity > Budget.letRecLiftMaxParams
        || anyCallShadows goLvl fvLevelSet goBodyProp
        || anyCallShadows goLvl fvLevelSet recBody then
      descendLetRec liftExpr goLvl binds recBody
    else
      emitSingletonWorker liftExpr isUncurried goLvl goIdent binds qs goBodyProp recBody propFrames
        rawFvs

emitSingletonWorker
  :: (NeutralExpr -> State LiftState NeutralExpr)
  -> Boolean
  -> Level
  -> Ident
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> Array Binder
  -> NeutralExpr
  -> NeutralExpr
  -> Array LetFrame
  -> Array Binder
  -> State LiftState NeutralExpr
emitSingletonWorker liftExpr isUncurried goLvl goIdent binds qs goBodyProp recBody propFrames rawFvs =
  do
    st <- get
    let arity = A.length qs
    let rewriteCalls = if isUncurried then rewriteSaturatedUncurriedCalls else rewriteSaturatedCalls
    let workerIdx = st.nextWorker
    let workerIdent = Ident (st.prefix <> show workerIdx <> "_" <> sanitizeIdent (unwrap goIdent))
    let workerVar = NeutralExpr (Var (Qualified (Just st.modName) workerIdent))
    let fvMapping = buildFvMapping (max (maxLevel goBodyProp) (maxLevel recBody) + 1) rawFvs
    let fvBinders = map (\m -> Tuple m.newId m.newLvl) fvMapping
    let fvWorkerRefs = map (\m -> NeutralExpr (Local m.newId m.newLvl)) fvMapping
    let fvCallSiteRefs = map (\m -> NeutralExpr (Local m.oldMb m.oldLvl)) fvMapping
    let
      renamedBody = foldl
        (\b m -> renameLevelWithIdent m.oldLvl m.newId m.newLvl b)
        goBodyProp
        fvMapping
    let workerBodyRaw = rewriteCalls goLvl arity workerVar fvWorkerRefs renamedBody
    let newRecBodyRaw = rewriteCalls goLvl arity workerVar fvCallSiteRefs recBody
    case NEA.fromArray (fvBinders <> qs) of
      Just allParams -> do
        -- Reserve worker index & name BEFORE descending into workerBodyRaw / newRecBodyRaw
        modify_ \s ->
          s { nextWorker = workerIdx + 1, privateNames = Set.insert workerIdent s.privateNames }
        workerBody <- liftExpr workerBodyRaw
        let workerExpr = NeutralExpr (Abs allParams workerBody)
        let workerGroup = { recursive: true, bindings: [ Tuple workerIdent workerExpr ] }
        modify_ \s -> s { liftedGroups = A.snoc s.liftedGroups workerGroup }
        newRecBody <- liftExpr newRecBodyRaw
        pure (rewrapLetFrames propFrames newRecBody)
      Nothing -> descendLetRec liftExpr goLvl binds recBody

isDirectWorkerCallTo :: Boolean -> Level -> Int -> NeutralExpr -> Boolean
isDirectWorkerCallTo false target arity expr = isDirectCallTo target arity expr
isDirectWorkerCallTo true target arity expr = case peel expr of
  UncurriedApp fn args -> case peel fn of
    Local _ l | l == target && A.length args == arity -> true
    _ -> false
  _ -> false

isDirectCallTo :: Level -> Int -> NeutralExpr -> Boolean
isDirectCallTo target arity expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Local _ l | l == target && A.length allArgs == arity -> true
      _ -> false

isImmediateSingleUseTco :: Level -> Int -> NeutralExpr -> NeutralExpr -> Boolean
isImmediateSingleUseTco target arity goBody recBody =
  isDirectCallTo target arity recBody
    && countLevel target recBody == 1
    && allCallsInTailPos target arity goBody

allCallsInTailPos :: Level -> Int -> NeutralExpr -> Boolean
allCallsInTailPos target arity expr = case peel expr of
  App _ _ ->
    let
      Tuple head allArgs = collectFlatApps expr
    in
      case peel head of
        Local _ l
          | l == target
          , A.length allArgs == arity ->
              all (\a -> countLevel target a == 0) allArgs
        _ -> countLevel target expr == 0
  Let _ l val body ->
    countLevel target val == 0 && (l == target || allCallsInTailPos target arity body)
  Branch pairs def ->
    all (\(Pair c b) -> countLevel target c == 0 && allCallsInTailPos target arity b)
      (NEA.toArray pairs)
      && allCallsInTailPos target arity def
  _ -> countLevel target expr == 0

allUncurriedCallsSaturated :: Level -> Int -> NeutralExpr -> Boolean
allUncurriedCallsSaturated target arity (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  UncurriedApp fn args ->
    case peel fn of
      Local _ l | l == target ->
        A.length args == arity && all (allUncurriedCallsSaturated target arity) args
      _ ->
        allUncurriedCallsSaturated target arity fn
          && all (allUncurriedCallsSaturated target arity) args
  Let _ l val body ->
    allUncurriedCallsSaturated target arity val
      && (l == target || allUncurriedCallsSaturated target arity body)
  EffectBind _ l val body ->
    allUncurriedCallsSaturated target arity val
      && (l == target || allUncurriedCallsSaturated target arity body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params)
      || allUncurriedCallsSaturated target arity body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params
      || allUncurriedCallsSaturated target arity body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params
      || allUncurriedCallsSaturated target arity body
  LetRec l binds body ->
    l == target
      ||
        ( all (\(Tuple _ v) -> allUncurriedCallsSaturated target arity v) (NEA.toArray binds)
            && allUncurriedCallsSaturated target arity body
        )
  other -> foldl (\acc child -> acc && allUncurriedCallsSaturated target arity child) true other

rewriteSaturatedUncurriedCalls
  :: Level -> Int -> NeutralExpr -> Array NeutralExpr -> NeutralExpr -> NeutralExpr
rewriteSaturatedUncurriedCalls target arity workerVar extraArgs (NeutralExpr syntax) =
  let
    recur = rewriteSaturatedUncurriedCalls target arity workerVar extraArgs
  in
    case syntax of
      UncurriedApp fn args ->
        case peel fn of
          Local _ l
            | l == target
            , A.length args == arity ->
                case NEA.fromArray (extraArgs <> map recur args) of
                  Just neArgs -> NeutralExpr (App workerVar neArgs)
                  Nothing -> NeutralExpr (map recur syntax)
          _ -> NeutralExpr (map recur syntax)
      other -> mapNonShadowed target recur other

rewriteSaturatedCalls
  :: Level -> Int -> NeutralExpr -> Array NeutralExpr -> NeutralExpr -> NeutralExpr
rewriteSaturatedCalls target arity workerVar extraArgs expr@(NeutralExpr syntax) =
  let
    recur = rewriteSaturatedCalls target arity workerVar extraArgs
  in
    case syntax of
      App _ _ ->
        let
          Tuple head allArgs = collectFlatApps expr
        in
          case peel head of
            Local _ l
              | l == target
              , A.length allArgs == arity ->
                  case NEA.fromArray (extraArgs <> map recur allArgs) of
                    Just neArgs -> NeutralExpr (App workerVar neArgs)
                    Nothing -> NeutralExpr (map recur syntax)
            _ -> NeutralExpr (map recur syntax)
      other -> mapNonShadowed target recur other
