-- | General typed-AST simplifications on `NeutralExpr`, run up to
-- | `Budget.simplifyMaxRounds` outer fixpoint rounds while top-level arities
-- | stabilize: top-level HOF specialization, algebraic & `Record.Builder`
-- | folding, copy propagation, `Let`/`EffectBind`/`LetRec` rewrites, and
-- | branch normalizations.
module Phpurs.TastPass.Simplify (optimize) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldr)
import Data.Maybe (Maybe(..), maybe)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (Binder, local, peel, qualified)
import Phpurs.TastPass.Common.Scope (countLevelCap, hasFreeLevel)
import Phpurs.TastPass.Simplify.Algebra
  ( BetaReduced(..)
  , betaReduceApp
  , flattenKnownPartialApp
  , liftLetOutOfApp
  , simplifyStringLenZeroCmp
  , tryCopyPropLocal
  , tryFoldIntPrimOp
  )
import Phpurs.TastPass.Simplify.AppDispatch (lowerSpecialApp, stepRecordLet)
import Phpurs.TastPass.Simplify.Branches
  ( commuteAppBranchArg
  , commuteBranchApp
  , foldConstBranches
  , liftLetOutOfLocalAppArg
  , simplifyIdentityBranchRewraps
  , tryCollapseIdentityBranch
  , tryFuseSameShapeRecordBranch
  )
import Phpurs.TastPass.Simplify.CaseOfCase (tryCommuteLetBranch)
import Phpurs.TastPass.Simplify.ChurchBranch (tryFuseBranchConsumers)
import Phpurs.TastPass.Simplify.DataElim
  ( tryElimCtorLet
  , tryProjectCtorField
  , tryProjectLitRecord
  )
import Phpurs.TastPass.Simplify.Effects (tryLowerEffectRef)
import Phpurs.TastPass.Simplify.Hoist
  ( tryFloatRecAbs
  , tryInlineVarCallLet
  , tryPushCtorProjection
  )
import Phpurs.TastPass.Simplify.Inline
  ( tryInlineConstLet
  , tryInlinePartialLocalApp
  , tryInlinePgFailLet
  , tryUncurrySaturatedLetRec
  )
import Phpurs.TastPass.Simplify.JoinPoint (tryInlineJoinPointLet)
import Phpurs.TastPass.Simplify.Lazy (tryFuseLazyLet)
import Phpurs.TastPass.Simplify.OrdDeforest (matchOrdImpl, ordTagOf, tryDeforestOrdLet)
import Phpurs.TastPass.Simplify.ParametricCurry (tryParametricHandlerCurry)
import Phpurs.TastPass.Simplify.PartialHof (collectLocalHofs, trySpecializeTopApp)
import Phpurs.TastPass.Simplify.RecordBuilder (tryFoldRecordBuilderCall)
import Phpurs.TastPass.Simplify.Scope (SpineHooks)
import Phpurs.TastPass.Simplify.SingleCall (tryInlineSingleCallLet)
import Phpurs.TastPass.Simplify.Support
  ( SimplifyCtx
  , freshenIfSameLevel
  , isNeutralEffectNode
  , isPureAllocOrAtom
  , letMaxUsesCap
  , samePurePath
  )
import Phpurs.TastPass.Simplify.TopLevel (collectLocalArities, flattenTopAbs)
import Phpurs.TastPass.Simplify.Trichotomy (tryFoldTrichotomyBranch)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident, Literal(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendSyntax(..)
  , Level
  , Pair
  )

optimize :: BackendModule -> BackendModule
optimize mod = go Budget.simplifyMaxRounds (collectLocalArities mod) mod
  where
  go remaining arities curMod =
    let
      hofs = collectLocalHofs curMod
      ctx = { modName: curMod.name, localArities: arities }
      nextBindings = map
        ( \g -> g
            { bindings = map
                ( \(Tuple ident expr) ->
                    let
                      spec =
                        if g.recursive then expr
                        else case trySpecializeTopApp curMod.name arities hofs ident expr of
                          Just s -> s
                          Nothing -> expr
                      base0 = flattenTopAbs (simplify ctx Budget.simplifyDepth spec)
                      base =
                        if g.recursive then base0
                        else maybe base0 identity (tryParametricHandlerCurry base0)
                      floated =
                        if g.recursive && A.length g.bindings == 1 then
                          tryFloatRecAbs curMod.name ident base
                        else base
                    in
                      Tuple ident floated
                )
                g.bindings
            }
        )
        curMod.bindings
      nextMod = curMod { bindings = nextBindings }
      nextArities = collectLocalArities nextMod
    in
      if remaining <= 1 || nextArities == arities then nextMod
      else go (remaining - 1) nextArities nextMod

simplify :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr
simplify ctx fuel (NeutralExpr syntax) =
  let
    descended = NeutralExpr (map (simplify ctx fuel) syntax)
  in
    if fuel <= 0 then descended else step ctx fuel descended

step :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr
step ctx fuel expr@(NeutralExpr syntax) = case syntax of
  App fn args -> stepApp ctx fuel expr fn args
  UncurriedApp fn args -> stepUncurriedApp ctx fuel expr fn args
  Accessor target acc -> case peel target of
    Let ident lvl val inner ->
      stepLet ctx (fuel - 1) ident lvl val (step ctx (fuel - 1) (NeutralExpr (Accessor inner acc)))
    _ -> case acc of
      GetProp prop -> maybe expr identity (tryProjectLitRecord target prop)
      GetCtorField _ _ _ _ _ idx -> maybe expr identity (tryProjectCtorField target idx)
      _ -> expr
  CtorSaturated q _ _ _ [ Tuple _ f0, Tuple _ f1 ]
    | q == tupleQual
    , Accessor s0 (GetCtorField q0 _ _ _ _ 0) <- peel f0
    , Accessor s1 (GetCtorField q1 _ _ _ _ 1) <- peel f1
    , q0 == tupleQual
    , q1 == tupleQual
    , samePurePath s0 s1 -> s0
  Let ident lvl val body -> stepLet ctx fuel ident lvl val body
  LetRec goLvl binds recBody ->
    case tryUncurrySaturatedLetRec goLvl binds recBody of
      Just uncurried -> simplify ctx (fuel - 1) uncurried
      Nothing -> expr
  EffectBind ident lvl val body -> stepEffectBind ctx fuel expr ident lvl val body
  Branch pairs def -> stepBranch ctx fuel expr pairs def
  PrimOp (Op1 (OpIsTag tag) arg) ->
    case ordTagOf tag, matchOrdImpl arg of
      Just cmpOp, Just { op, left, right } ->
        NeutralExpr (PrimOp (Op2 (op cmpOp) left right))
      _, _ -> expr
  PrimOp (Op2 (OpIntOrd cmpOp) left right) ->
    maybe expr identity (simplifyStringLenZeroCmp cmpOp left right)
  PrimOp (Op2 op left right) ->
    maybe expr identity (tryFoldIntPrimOp op left right)
  Abs params body
    | [ Tuple _ pLvl ] <- NEA.toArray params
    , App fn args <- peel body
    , [ arg ] <- NEA.toArray args
    , Local _ aLvl <- peel arg
    , aLvl == pLvl
    , Local _ fLvl <- peel fn
    , fLvl /= pLvl -> fn
  _ -> expr
  where
  tupleQual = qualified "Data.Tuple" "Tuple"

stepUncurriedApp
  :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr -> Array NeutralExpr -> NeutralExpr
stepUncurriedApp ctx fuel expr fn args = case tryLowerEffectRef expr of
  Just lowered -> simplify ctx (fuel - 1) lowered
  Nothing -> case tryFoldRecordBuilderCall ctx.modName expr of
    Just folded -> simplify ctx (fuel - 1) folded
    Nothing -> case peel fn of
      UncurriedAbs params body | A.length params == A.length args ->
        stepWrapLets ctx (fuel - 1) (A.zip params args) body
      _ -> case liftLetOutOfLocalAppArg true fn args of
        Just lifted -> simplify ctx (fuel - 1) lifted
        Nothing -> maybe expr (simplify ctx (fuel - 1)) (commuteAppBranchArg true fn args)

stepApp
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> NeutralExpr
  -> NEA.NonEmptyArray NeutralExpr
  -> NeutralExpr
stepApp ctx fuel expr fn args = case lowerSpecialApp ctx expr of
  Just r -> simplify ctx (fuel - 1) r
  Nothing -> stepAppRest ctx fuel expr fn args

stepAppRest
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> NeutralExpr
  -> NEA.NonEmptyArray NeutralExpr
  -> NeutralExpr
stepAppRest ctx fuel expr fn args = case betaReduceApp fn args of
  Just (BetaExact binds body) -> stepWrapLets ctx (fuel - 1) binds body
  Just (BetaOver binds body remArgs) ->
    stepWrapLets ctx (fuel - 1) binds (stepNext ctx (fuel - 1) (NeutralExpr (App body remArgs)))
  Nothing -> case flattenKnownPartialApp ctx fn args of
    Just flattened -> stepNext ctx (fuel - 1) flattened
    Nothing -> case liftLetOutOfApp fn args of
      Just { ident, level, value, inner } ->
        stepLetNext ctx (fuel - 1) ident level value
          (stepNext ctx (fuel - 1) (NeutralExpr (App inner args)))
      Nothing -> case commuteBranchApp fn args of
        Just commuted -> simplify ctx (fuel - 1) commuted
        Nothing -> case liftLetOutOfLocalAppArg false fn (NEA.toArray args) of
          Just lifted -> simplify ctx (fuel - 1) lifted
          Nothing -> maybe expr (simplify ctx (fuel - 1))
            (commuteAppBranchArg false fn (NEA.toArray args))

stepNext :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr
stepNext ctx fuel expr = if fuel <= 0 then expr else step ctx fuel expr

stepWrapLets :: SimplifyCtx -> Int -> Array (Tuple Binder NeutralExpr) -> NeutralExpr -> NeutralExpr
stepWrapLets ctx fuel binds body =
  foldr (\(Tuple (Tuple mbId lvl) arg) acc -> stepLetNext ctx fuel mbId lvl arg acc) body binds

spineHooks :: SimplifyCtx -> Int -> SpineHooks
spineHooks ctx fuel =
  { simplifySite: stepNext ctx (fuel - 1), stepAncestor: stepNext ctx (fuel - 1) }

stepLet
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLet ctx fuel ident lvl val body
  | local lvl body = val
  | Just propagated <- tryCopyPropLocal lvl val body = propagated
  | otherwise = case peel val of
      Abs _ _ -> stepLetLambda ctx fuel ident lvl val body
      UncurriedAbs _ _ -> stepLetLambda ctx fuel ident lvl val body
      _
        | isPureAllocOrAtom val && not (hasFreeLevel lvl body) -> body
      Let id2 l2 v1 v2 ->
        let
          Tuple l2' v2' = freshenIfSameLevel lvl l2 val body v2
          inner = stepLetNext ctx (fuel - 1) ident lvl v2' body
        in
          stepLetNext ctx (fuel - 1) id2 l2' v1 inner
      _ -> case stepLetEffectBody ctx fuel lvl val body of
        Just lifted -> lifted
        Nothing -> stepLetRewrites ctx fuel ident lvl val body

stepLetNext
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLetNext ctx fuel ident lvl val body =
  if fuel <= 0 then NeutralExpr (Let ident lvl val body)
  else stepLet ctx fuel ident lvl val body

stepEffectBindNext
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepEffectBindNext ctx fuel ident lvl val body =
  let
    node = NeutralExpr (EffectBind ident lvl val body)
  in
    if fuel <= 0 then node else stepEffectBind ctx fuel node ident lvl val body

stepLetLambda
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLetLambda ctx fuel ident lvl val body =
  let
    uses = countLevelCap letMaxUsesCap lvl body
  in
    if uses == 0 then body
    else case stepLetEffectBody ctx fuel lvl val body of
      Just lifted -> lifted
      Nothing ->
        let
          hooks = spineHooks ctx fuel
        in
          case tryInlinePgFailLet hooks uses lvl val body of
            Just inlinedPg -> inlinedPg
            Nothing -> case tryInlineSingleCallLet hooks (Just uses) lvl val body of
              Just inlined -> inlined
              Nothing -> case tryInlineJoinPointLet hooks uses lvl val body of
                Just inlinedJoin -> inlinedJoin
                Nothing -> NeutralExpr (Let ident lvl val body)

stepLetEffectBody
  :: SimplifyCtx -> Int -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
stepLetEffectBody ctx fuel lvl val body = case peel body of
  EffectBind id2 l2 target innerBody
    | local lvl target && not (hasFreeLevel lvl innerBody) ->
        Just (stepEffectBindNext ctx (fuel - 1) id2 l2 val innerBody)
  EffectDefer deferred
    | isNeutralEffectNode val
    , EffectBind id2 l2 target innerBody <- peel deferred
    , local lvl target && not (hasFreeLevel lvl innerBody) ->
        Just (NeutralExpr (EffectDefer (stepEffectBindNext ctx (fuel - 1) id2 l2 val innerBody)))
  _ -> Nothing

stepLetRewrites
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLetRewrites ctx fuel ident lvl val body = case peel val of
  Lit (LitRecord _) ->
    resimplify (stepRecordLet ctx.modName ident lvl val body)
  CtorSaturated _ _ _ _ _ -> resimplify (tryElimCtorLet lvl val body)
  Branch _ _ -> case tryPushCtorProjection false ident lvl val body of
    Just pushed -> simplify ctx (fuel - 1) pushed
    Nothing -> case tryCommuteLetBranch ident lvl val body of
      Just commuted -> simplify ctx (fuel - 1) commuted
      Nothing -> case tryFuseBranchConsumers ident lvl val body of
        Just fused -> simplify ctx (fuel - 1) fused
        Nothing -> maybe unchanged identity
          (tryInlineSingleCallLet (spineHooks ctx fuel) Nothing lvl val body)
  Let _ _ _ _ -> resimplify (tryPushCtorProjection false ident lvl val body)
  EffectBind _ _ _ _ ->
    maybe unchanged identity (tryInlineSingleCallLet (spineHooks ctx fuel) Nothing lvl val body)
  EffectDefer _ ->
    maybe unchanged identity (tryInlineSingleCallLet (spineHooks ctx fuel) Nothing lvl val body)
  PrimEffect _ ->
    maybe unchanged identity (tryInlineSingleCallLet (spineHooks ctx fuel) Nothing lvl val body)
  EffectPure _ ->
    maybe unchanged identity (tryInlineSingleCallLet (spineHooks ctx fuel) Nothing lvl val body)
  Var _ -> resimplify (tryInlineVarCallLet lvl val body)
  App _ _ -> stepLetAppRewrites ctx fuel ident lvl val body
  UncurriedApp _ _ -> resimplify (tryDeforestOrdLet lvl val body)
  _ -> unchanged
  where
  unchanged = NeutralExpr (Let ident lvl val body)
  resimplify = maybe unchanged (simplify ctx (fuel - 1))

stepLetAppRewrites
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLetAppRewrites ctx fuel ident lvl val body =
  case tryElimCtorLet lvl val body of
    Just elimCtor -> simplify ctx (fuel - 1) elimCtor
    Nothing -> case tryDeforestOrdLet lvl val body of
      Just deforested -> simplify ctx (fuel - 1) deforested
      Nothing -> case tryInlineConstLet lvl val body of
        Just inlinedConst -> simplify ctx (fuel - 1) inlinedConst
        Nothing -> case tryInlinePartialLocalApp ctx lvl val body of
          Just inlinedPartial -> simplify ctx (fuel - 1) inlinedPartial
          Nothing -> case tryFuseLazyLet (spineHooks ctx fuel) lvl val body of
            Just fusedLazy -> fusedLazy
            Nothing -> case tryInlineSingleCallLet (spineHooks ctx fuel) Nothing lvl val body of
              Just inlined -> inlined
              Nothing -> NeutralExpr (Let ident lvl val body)

stepEffectBind
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> Maybe Ident
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
stepEffectBind ctx fuel expr ident lvl val body = case peel val of
  EffectBind id2 l2 m k ->
    let
      Tuple l2' k' = freshenIfSameLevel lvl l2 val body k
      inner = stepEffectBindNext ctx (fuel - 1) ident lvl k' body
    in
      stepEffectBindNext ctx (fuel - 1) id2 l2' m inner
  Let id2 l2 v m | isNeutralEffectNode m ->
    let
      Tuple l2' m' = freshenIfSameLevel lvl l2 val body m
      inner = stepEffectBindNext ctx (fuel - 1) ident lvl m' body
    in
      stepLetNext ctx (fuel - 1) id2 l2' v inner
  EffectPure v | isNeutralEffectNode body ->
    stepLetNext ctx (fuel - 1) ident lvl v body
  EffectDefer inner ->
    stepEffectBindNext ctx (fuel - 1) ident lvl inner body
  _ -> maybe expr (simplify ctx (fuel - 1)) (tryPushCtorProjection true ident lvl val body)

stepBranch
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> NEA.NonEmptyArray (Pair NeutralExpr)
  -> NeutralExpr
  -> NeutralExpr
stepBranch ctx fuel expr pairs def = case foldConstBranches pairsArr def of
  Just folded -> simplify ctx (fuel - 1) folded
  Nothing -> case tryCollapseIdentityBranch pairsArr def of
    Just idRes -> simplify ctx (fuel - 1) idRes
    Nothing -> case tryFoldTrichotomyBranch pairsArr of
      Just triRes -> simplify ctx (fuel - 1) triRes
      Nothing -> case simplifyIdentityBranchRewraps pairsArr >>= NEA.fromArray of
        Just nePairs -> simplify ctx (fuel - 1) (NeutralExpr (Branch nePairs def))
        Nothing -> maybe expr (simplify ctx (fuel - 1)) (tryFuseSameShapeRecordBranch pairsArr def)
  where
  pairsArr = NEA.toArray pairs
