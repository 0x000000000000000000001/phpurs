-- | Float `EffectDefer` wrappers out of pure-condition branches so top-level
-- | and lifted effectful functions avoid allocating per-call closures per arm.
module Phpurs.TastPass.LetRecLift.EffectFloat
  ( floatBranchEffectDefer
  , isPureBranchCond
  , tryFloatBranchEffectDefer
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, any)
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr
  ( LetFrame
  , collectFlatApps
  , peel
  , peelOuterTyped
  , rewrapLetFrames
  , rewrapOuterTyped
  )
import Phpurs.TastPass.LetRecLift.Support (flattenAbs, isCheapAtomicVal)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendSyntax(..)
  , Pair(..)
  )

floatBranchEffectDefer :: NeutralExpr -> NeutralExpr
floatBranchEffectDefer expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case peel core of
      UncurriedAbs ps body | not (A.null ps) ->
        case tryFloatBranchEffectDefer body of
          Just floated -> rewrapOuterTyped outerTys (NeutralExpr (UncurriedAbs ps floated))
          Nothing -> expr
      _ -> case flattenAbs core of
        Just { params: ps, body } ->
          case tryFloatBranchEffectDefer body, NEA.fromArray ps of
            Just floated, Just nePs ->
              rewrapOuterTyped outerTys (NeutralExpr (Abs nePs floated))
            _, _ -> expr
        Nothing -> expr

tryFloatBranchEffectDefer :: NeutralExpr -> Maybe NeutralExpr
tryFloatBranchEffectDefer body =
  let
    Tuple outerFrames inner = extractPureBranchLets body
  in
    case peel inner of
      Branch pairs def
        | all (\(Pair c _) -> isPureBranchCond c) pairs ->
            case
              traverse (\(Pair c rhs) -> Tuple c <$> decomposeEffArm rhs) pairs,
              decomposeEffArm def
              of
              Just pairArms, Just defArm
                | defArm.explicit || any (\(Tuple _ a) -> a.explicit) pairArms ->
                    let
                      nePairs = map (\(Tuple c a) -> Pair c a.expr) pairArms
                    in
                      Just
                        ( NeutralExpr
                            ( EffectDefer
                                ( rewrapLetFrames outerFrames
                                    (NeutralExpr (Branch nePairs defArm.expr))
                                )
                            )
                        )
              _, _ -> Nothing
      _ -> Nothing

extractPureBranchLets :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractPureBranchLets expr = case peel expr of
  Let ident lvl val body | isCheapAtomicVal val || isPureBranchCond val ->
    let
      Tuple rest inner = extractPureBranchLets body
    in
      Tuple (A.cons { ident, level: lvl, value: val } rest) inner
  _ -> Tuple [] expr

decomposeEffArm :: NeutralExpr -> Maybe { explicit :: Boolean, expr :: NeutralExpr }
decomposeEffArm br =
  let
    Tuple brFrames brInner = extractPureBranchLets br
  in
    case peel brInner of
      EffectDefer eff -> Just { explicit: true, expr: rewrapLetFrames brFrames eff }
      Branch _ _ -> case tryFloatBranchEffectDefer brInner of
        Just (NeutralExpr (EffectDefer innerEff)) ->
          Just { explicit: true, expr: rewrapLetFrames brFrames innerEff }
        _ -> Nothing
      _ | isEffectBranchNode brInner ->
        Just { explicit: true, expr: rewrapLetFrames brFrames brInner }
      _ | isPureEffectCall brInner ->
        Just { explicit: false, expr: rewrapLetFrames brFrames brInner }
      _ -> Nothing

isPureEffectCall :: NeutralExpr -> Boolean
isPureEffectCall e =
  let
    Tuple head args = collectFlatApps e
  in
    not (A.null args) && isCallableRef head && all isPureBranchCond args
  where
  isCallableRef h = case peel h of
    Var _ -> true
    Local _ _ -> true
    _ -> false

isEffectBranchNode :: NeutralExpr -> Boolean
isEffectBranchNode e = case peel e of
  EffectBind _ _ _ _ -> true
  EffectPure _ -> true
  PrimEffect _ -> true
  UncurriedEffectApp _ _ -> true
  Let _ _ _ b -> isEffectBranchNode b
  _ -> false

isPureBranchCond :: NeutralExpr -> Boolean
isPureBranchCond e = case peel e of
  Lit _ -> true
  Local _ _ -> true
  Var _ -> true
  Accessor t (GetProp _) -> isPureBranchCond t
  Accessor t (GetCtorField _ _ _ _ _ _) -> isPureBranchCond t
  PrimOp (Op1 _ a) -> isPureBranchCond a
  PrimOp (Op2 _ a b) -> isPureBranchCond a && isPureBranchCond b
  _ -> false
