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
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , LetFrame
  , collectFlatApps
  , distinct
  , peel
  , rewrapLetFrames
  )
import Phpurs.TastPass.Common.Scope
  ( allNonShadowed
  , countLevel
  , mapNonShadowed
  , maxBinderLevel
  , maxLevel
  , renameLevelWithIdent
  )
import Phpurs.TastPass.LetRecLift.PropHoist (hoistSinglePropFvs)
import Phpurs.TastPass.LetRecLift.Support
  ( LiftState
  , allCallsSaturated
  , anyCallShadows
  , buildFvMapping
  , collectFreeLocals
  , descendLetRec
  , flattenWorker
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
        -- Outer `Typed` annotations on `goVal` are intentionally dropped here
        -- because `Statements.purs` inlines the local self-TCO loop directly
        -- into a `goto` loop without a PHP function signature.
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
    fvLevelSet = Set.fromFoldable fvLevels
  in
    if
      not (distinct fvLevels)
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
    let workerIdx = st.nextWorker
    let workerIdent = Ident (st.prefix <> show workerIdx <> "_" <> sanitizeIdent (unwrap goIdent))
    let workerVar = NeutralExpr (Var (Qualified (Just st.modName) workerIdent))
    let
      freshBase =
        max (unwrap goLvl)
          (max (maxBinderLevel qs) (max (maxLevel goBodyProp) (maxLevel recBody))) + 1
    let fvMapping = buildFvMapping freshBase rawFvs
    let fvBinders = map (\m -> Tuple m.newId m.newLvl) fvMapping
    let fvWorkerRefs = map (\m -> NeutralExpr (Local m.newId m.newLvl)) fvMapping
    let fvCallSiteRefs = map (\m -> NeutralExpr (Local m.oldMb m.oldLvl)) fvMapping
    let
      renamedBody = foldl
        (\b m -> renameLevelWithIdent m.oldLvl m.newId m.newLvl b)
        goBodyProp
        fvMapping
    let
      workerBodyRaw = rewriteWorkerCalls isUncurried goLvl arity workerVar fvWorkerRefs renamedBody
    let newRecBodyRaw = rewriteWorkerCalls isUncurried goLvl arity workerVar fvCallSiteRefs recBody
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
allUncurriedCallsSaturated target arity = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    UncurriedApp fn args -> case peel fn of
      Local _ l | l == target -> A.length args == arity && all go args
      _ -> go fn && all go args
    other -> allNonShadowed target go other

rewriteWorkerCalls
  :: Boolean -> Level -> Int -> NeutralExpr -> Array NeutralExpr -> NeutralExpr -> NeutralExpr
rewriteWorkerCalls isUncurried target arity workerVar extraArgs = go
  where
  rewriteCall fn args syntax = case peel fn of
    Local _ l
      | l == target
      , A.length args == arity ->
          case NEA.fromArray (extraArgs <> map go args) of
            Just neArgs -> NeutralExpr (App workerVar neArgs)
            Nothing -> NeutralExpr (map go syntax)
    _ -> NeutralExpr (map go syntax)
  go expr@(NeutralExpr syntax) = case syntax of
    UncurriedApp fn args | isUncurried -> rewriteCall fn args syntax
    App _ _ | not isUncurried ->
      let
        Tuple head allArgs = collectFlatApps expr
      in
        rewriteCall head allArgs syntax
    other -> mapNonShadowed target go other
