-- | Bounded beta-reduction of small non-recursive local join-point lambdas
-- | (for example PBO pattern-match join closures called in 2..3 branches).
module Phpurs.TastPass.Simplify.JoinPoint
  ( tryInlineJoinPointLet
  ) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldM)
import Data.List (List(..))
import Data.List as List
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (collectFlatApps, peel)
import Phpurs.TastPass.Common.Scope
  ( anyBindsLevel
  , anyNonShadowed
  , freeLevels
  , maxLevel
  )
import Phpurs.TastPass.Simplify.Scope
  ( SpineHooks
  , allUsesAreSaturatedCalls
  , allUsesAreSaturatedUncurriedCalls
  , freshenBindersM
  , hasFreeLevel
  , traverseChangedNonShadowed
  )
import Phpurs.TastPass.Simplify.Support (exprSizeCap)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

-- | Inline `let j = \ps -> rhs in body` when `j` is called 2..joinPointMaxUses
-- | times in saturated call position, `rhs` is compact, and no free variable of
-- | `val` is shadowed at any call site. Eliminates unconditional closure
-- | allocation on function entry and unlocks downstream ADT reuse.
tryInlineJoinPointLet
  :: SpineHooks -> Int -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineJoinPointLet hooks uses lvl val body =
  if uses < 2 || uses > Budget.joinPointMaxUses then Nothing
  else case peel val of
    UncurriedAbs params rhs ->
      inlineJoin hooks lvl val true (A.length params) rhs body
    _ -> case flattenAbs val of
      Just { arity, rhs } -> inlineJoin hooks lvl val false arity rhs body
      Nothing -> Nothing

flattenAbs :: NeutralExpr -> Maybe { arity :: Int, rhs :: NeutralExpr }
flattenAbs e = case peel e of
  Abs ps body -> Just (go (NEA.length ps) body)
  _ -> Nothing
  where
  go n b = case peel b of
    Abs ps' b' -> go (n + NEA.length ps') b'
    _ -> { arity: n, rhs: b }

-- | Check cheap bounded size guard BEFORE scanning `body` for deferred/rec
-- | uses, computing `freeLevels val`, and validating saturated call sites.
inlineJoin
  :: SpineHooks
  -> Level
  -> NeutralExpr
  -> Boolean
  -> Int
  -> NeutralExpr
  -> NeutralExpr
  -> Maybe NeutralExpr
inlineJoin hooks lvl val isUncurried arity rhs body =
  if exprSizeCap (Budget.joinPointMaxNodes + 1) rhs > Budget.joinPointMaxNodes then Nothing
  else if hasUseInsideDeferredOrRec lvl body then Nothing
  else
    let
      valFvs = freeLevels val
      mbArity =
        if isUncurried then
          if allUsesAreSaturatedUncurriedCalls lvl arity valFvs body then Just arity else Nothing
        else if allUsesAreSaturatedCalls lvl arity valFvs body then Just arity
        else if allUsesAreSaturatedCalls lvl 1 valFvs body then Just 1
        else Nothing
    in
      case mbArity of
        Nothing -> Nothing
        Just minArity -> Just
          ( replaceJoinCalls hooks lvl val isUncurried minArity
              (max (maxLevel val) (maxLevel body) + 1)
              body
          )

-- | Preserve local lambdas invoked inside deferred effect loops (`EffectDefer`,
-- | `UncurriedEffectAbs`, `LetRec`), such as PBO-inlined `tailRecM` step
-- | functions consumed by `EffectLoops.TailRec.tryTranslateTailRecLet`.
hasUseInsideDeferredOrRec :: Level -> NeutralExpr -> Boolean
hasUseInsideDeferredOrRec target = go
  where
  go (NeutralExpr syntax) = case syntax of
    EffectDefer inner -> hasFreeLevel target inner
    UncurriedEffectAbs params inner ->
      not (anyBindsLevel target params) && hasFreeLevel target inner
    LetRec l binds inner ->
      l /= target
        && (NEA.any (\(Tuple _ v) -> hasFreeLevel target v) binds || hasFreeLevel target inner)
    other -> anyNonShadowed target go other

replaceJoinCalls
  :: SpineHooks -> Level -> NeutralExpr -> Boolean -> Int -> Int -> NeutralExpr -> NeutralExpr
replaceJoinCalls hooks target replacement isUncurried arity startBase expr =
  case runState (rewriteJoin hooks target replacement isUncurried arity expr) startBase of
    Tuple (Tuple _ res) _ -> res

rewriteJoin
  :: SpineHooks
  -> Level
  -> NeutralExpr
  -> Boolean
  -> Int
  -> NeutralExpr
  -> State Int (Tuple Boolean NeutralExpr)
rewriteJoin hooks target replacement isUncurried arity expr@(NeutralExpr syntax) = case syntax of
  UncurriedApp fn callArgs
    | isUncurried
    , Local _ l <- peel fn
    , l == target
    , A.length callArgs == arity -> do
        args' <- rewriteArgs callArgs
        freshRep <- freshenBindersM replacement
        pure (Tuple true (hooks.simplifySite (NeutralExpr (UncurriedApp freshRep args'))))
  App _ _
    | not isUncurried
    , Tuple head callArgs <- collectFlatApps expr
    , Local _ l <- peel head
    , l == target
    , A.length callArgs >= arity -> do
        args' <- rewriteArgs callArgs
        freshRep <- freshenBindersM replacement
        case NEA.fromArray args' of
          Just neArgs ->
            pure (Tuple true (hooks.simplifySite (NeutralExpr (App freshRep neArgs))))
          Nothing -> pure (Tuple false expr)
  other ->
    traverseChangedNonShadowed target hooks.stepAncestor
      (rewriteJoin hooks target replacement isUncurried arity)
      expr
      other
  where
  rewriteArgs args = do
    rev <- foldM
      ( \acc a -> do
          Tuple _ a' <- rewriteJoin hooks target replacement isUncurried arity a
          pure (Cons a' acc)
      )
      Nil
      args
    pure (A.fromFoldable (List.reverse rev))
