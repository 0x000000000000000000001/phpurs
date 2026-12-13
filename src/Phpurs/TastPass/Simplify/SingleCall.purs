-- | Single-use `Let`-bound lambda and pure partial constructor inlining in
-- | direct call position. Safely crosses `EffectBind` / `EffectPure` because
-- | admitted values (`Abs`, `UncurriedAbs`, pure partial ctors) have no effects.
module Phpurs.TastPass.Simplify.SingleCall (tryInlineSingleCallLet) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.Names (isUpperStart)
import Phpurs.TastPass.Common.NeutralExpr (collectFlatApps, local, peel)
import Phpurs.TastPass.Common.Scope (countLevelCap, freeLevels)
import Phpurs.TastPass.Simplify.Scope
  ( SpineHooks
  , UniqueStep(..)
  , hasFreeLevel
  , replaceUniqueOccurrence
  )
import Phpurs.TastPass.Simplify.Support (isPureAllocOrAtom, isStrictAtomicPure)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))
import PureScript.Backend.Optimizer.Syntax as Syn

-- | Inline a `Let`-bound lambda (`Abs` or `UncurriedAbs`) or pure partial
-- | data constructor application when it is referenced exactly once in direct
-- | call position outside any nested lambda/LetRec and free of variable capture.
-- | Re-simplifies only the replaced call redex and its enclosing spine.
tryInlineSingleCallLet
  :: SpineHooks -> Maybe Int -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineSingleCallLet hooks mbUses lvl val body =
  let
    uses = case mbUses of
      Just u -> u
      Nothing -> countLevelCap 2 lvl body
  in
    if uses /= 1 then Nothing
    else case peel val of
      Abs _ _ -> case inlineCallSite hooks true lvl val body of
        Just res -> Just res
        Nothing -> inlineArgSite hooks lvl val body
      UncurriedAbs _ _ -> case inlineCallSite hooks true lvl val body of
        Just res -> Just res
        Nothing -> inlineArgSite hooks lvl val body
      App _ _ | isPurePartialCtor val || isPurePartialTraverse val ->
        inlineCallSite hooks false lvl val body
      Branch _ _ ->
        inlineBranchCallSite hooks lvl val body
      EffectBind _ _ _ _ ->
        inlineEffectBindSite hooks lvl val body
      EffectDefer inner ->
        inlineEffectBindSite hooks lvl inner body
      PrimEffect _ ->
        inlineEffectBindSite hooks lvl val body
      EffectPure v | isPureAllocOrAtom v ->
        inlineEffectBindSite hooks lvl val body
      _ -> Nothing

-- | Sink a single-use `Let`-bound pure `Effect` thunk (`EffectBind`, `PrimEffect`,
-- | or pure `EffectPure`) into its unique `EffectBind` execution site within the
-- | same function scope (never crossing `Abs` or `LetRec`, avoiding capture).
inlineEffectBindSite :: SpineHooks -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
inlineEffectBindSite hooks target val body =
  case go (freeLevels val) body of
    Tuple true body' -> Just body'
    Tuple false _ -> Nothing
  where
  wrapIf ch mk expr = Tuple ch (if ch then mk else expr)

  go :: Set Level -> NeutralExpr -> Tuple Boolean NeutralExpr
  go repFvs expr@(NeutralExpr syntax) = case syntax of
    Typed ty inner ->
      let Tuple ch inner' = go repFvs inner in wrapIf ch (NeutralExpr (Typed ty inner')) expr
    Syn.TypeApp inner ty ->
      let Tuple ch inner' = go repFvs inner in wrapIf ch (NeutralExpr (Syn.TypeApp inner' ty)) expr
    EffectBind id l m k
      | local target m && not (hasFreeLevel target k) ->
          Tuple true (hooks.simplifySite (NeutralExpr (EffectBind id l val k)))
      | hasFreeLevel target m ->
          let
            Tuple ch m' = go repFvs m
          in
            wrapIf ch (hooks.stepAncestor (NeutralExpr (EffectBind id l m' k))) expr
      | l /= target && not (Set.member l repFvs) && hasFreeLevel target k ->
          let
            Tuple ch k' = go repFvs k
          in
            wrapIf ch (hooks.stepAncestor (NeutralExpr (EffectBind id l m k'))) expr
      | otherwise -> Tuple false expr
    Let id l v b
      | hasFreeLevel target v ->
          let
            Tuple ch v' = go repFvs v
          in
            wrapIf ch (hooks.stepAncestor (NeutralExpr (Let id l v' b))) expr
      | l /= target && not (Set.member l repFvs) && hasFreeLevel target b ->
          let
            Tuple ch b' = go repFvs b
          in
            wrapIf ch (hooks.stepAncestor (NeutralExpr (Let id l v b'))) expr
      | otherwise -> Tuple false expr
    Branch pairs def ->
      let
        Tuple chP pairs' = inlineEffectBindPairs target (go repFvs) pairs
        Tuple chD def' = if chP then Tuple false def else go repFvs def
      in
        wrapIf (chP || chD) (hooks.stepAncestor (NeutralExpr (Branch pairs' def'))) expr
    _ -> Tuple false expr

inlineEffectBindPairs
  :: Level
  -> (NeutralExpr -> Tuple Boolean NeutralExpr)
  -> NEA.NonEmptyArray (Pair NeutralExpr)
  -> Tuple Boolean (NEA.NonEmptyArray (Pair NeutralExpr))
inlineEffectBindPairs target go pairs =
  let
    step (Tuple found acc) p@(Pair c b)
      | found = Tuple true (A.snoc acc p)
      | hasFreeLevel target b && not (hasFreeLevel target c) =
          let Tuple ch b' = go b in Tuple ch (A.snoc acc (Pair c b'))
      | otherwise = Tuple false (A.snoc acc p)
    Tuple ch arr' = A.foldl step (Tuple false []) (NEA.toArray pairs)
  in
    case NEA.fromArray arr' of
      Just ne -> Tuple ch ne
      Nothing -> Tuple false pairs

inlineBranchCallSite :: SpineHooks -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
inlineBranchCallSite hooks lvl val body =
  replaceUniqueOccurrence
    { target: lvl
    , repFvs: freeLevels val
    , crossEffectBind: false
    , crossPureOps: false
    , crossAbs: false
    , onRebuilt: hooks.stepAncestor
    , onApp: \_ _ fn args ->
        if local lvl fn && NEA.all isStrictAtomicPure args then
          Just
            ( if A.all (not <<< hasFreeLevel lvl) (NEA.toArray args) then
                Replaced (hooks.simplifySite (NeutralExpr (App val args)))
              else Blocked
            )
        else Nothing
    , onUncurriedApp: \_ _ -> Nothing
    }
    body

inlineCallSite
  :: SpineHooks -> Boolean -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
inlineCallSite hooks allowCrossAbs lvl val body =
  replaceUniqueOccurrence
    { target: lvl
    , repFvs: freeLevels val
    , crossEffectBind: true
    , crossPureOps: true
    , crossAbs: allowCrossAbs
    , onRebuilt: hooks.stepAncestor
    , onApp: \_ _ fn args ->
        if local lvl fn then
          Just
            ( if A.all (not <<< hasFreeLevel lvl) (NEA.toArray args) then
                Replaced (hooks.simplifySite (NeutralExpr (App val args)))
              else Blocked
            )
        else Nothing
    , onUncurriedApp: \fn args ->
        if local lvl fn then
          Just
            ( if A.all (not <<< hasFreeLevel lvl) args then
                Replaced (hooks.simplifySite (NeutralExpr (UncurriedApp val args)))
              else Blocked
            )
        else Nothing
    }
    body

inlineArgSite :: SpineHooks -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
inlineArgSite hooks lvl val body =
  replaceUniqueOccurrence
    { target: lvl
    , repFvs: freeLevels val
    , crossEffectBind: true
    , crossPureOps: true
    , crossAbs: false
    , onRebuilt: hooks.stepAncestor
    , onApp: \_ _ fn args -> replaceUniqueArg fn (NEA.toArray args) \arr' ->
        case NEA.fromArray arr' of
          Just nea' -> Replaced (hooks.simplifySite (NeutralExpr (App fn nea')))
          Nothing -> Blocked
    , onUncurriedApp: \fn args -> replaceUniqueArg fn args \arr' ->
        Replaced (hooks.simplifySite (NeutralExpr (UncurriedApp fn arr')))
    }
    body
  where
  replaceUniqueArg fn arr rebuild =
    case A.findIndex (local lvl) arr of
      Nothing -> Nothing
      Just idx ->
        if hasFreeLevel lvl fn then Just Blocked
        else
          let
            otherHas = A.any identity (A.mapWithIndex (\i a -> i /= idx && hasFreeLevel lvl a) arr)
          in
            if otherHas then Just Blocked
            else case A.updateAt idx val arr of
              Just arr' -> Just (rebuild arr')
              Nothing -> Just Blocked

isPurePartialCtor :: NeutralExpr -> Boolean
isPurePartialCtor e =
  let
    Tuple head args = collectFlatApps e
  in
    case peel head of
      Var (Qualified _ (Ident name)) | isUpperStart name ->
        A.all isPureCtorArg args
      _ -> false

-- | Pure partial application of `Data.Traversable.traverseArrayImpl` (3 or 4
-- | pure arguments) so a unique downstream call saturates to 5 arguments and
-- | unlocks `ArrayLoops.Traverse` loop lowering.
isPurePartialTraverse :: NeutralExpr -> Boolean
isPurePartialTraverse e =
  let
    Tuple head args = collectFlatApps e
    n = A.length args
  in
    case peel head of
      Var (Qualified (Just (ModuleName "Data.Traversable")) (Ident "traverseArrayImpl"))
        | n == 3 || n == 4 -> A.all isPureTraverseArg args
      _ -> false

isPureTraverseArg :: NeutralExpr -> Boolean
isPureTraverseArg e =
  isPureAllocOrAtom e || case peel e of
    Var (Qualified _ (Ident name)) | isUpperStart name -> true
    Accessor inner (GetProp _) -> isPureTraverseArg inner
    App fn args -> case peel fn, NEA.toArray args of
      Accessor inner (GetProp _), [ arg ] -> case peel arg of
        Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> isPureTraverseArg inner
        PrimUndefined -> isPureTraverseArg inner
        _ -> false
      _, _ -> false
    _ -> false

isPureCtorArg :: NeutralExpr -> Boolean
isPureCtorArg e = case peel e of
  Local _ _ -> true
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Accessor t (GetCtorField _ _ _ _ _ _) -> case peel t of
    Local _ _ -> true
    _ -> false
  Accessor t (GetProp _) -> case peel t of
    Local _ _ -> true
    _ -> false
  _ -> false
