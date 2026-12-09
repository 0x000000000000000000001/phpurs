-- | Bounded beta-reduction of small non-recursive local join-point lambdas
-- | (for example PBO pattern-match join closures called in 2..3 branches).
module Phpurs.TastPass.Simplify.JoinPoint
  ( tryInlineJoinPointLet
  ) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Simplify.Scope
  ( allUsesAreSaturatedCalls
  , allUsesAreSaturatedUncurriedCalls
  , countLevel
  , freeLevels
  , freshenBindersM
  , maxLevel
  , traverseNonShadowed
  )
import Phpurs.TastPass.Simplify.Support (collectFlatApps, exprSize, peel)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

-- | Inline `let j = \ps -> rhs in body` when `j` is called 2..joinPointMaxUses
-- | times in saturated call position, `rhs` is compact, and no free variable of
-- | `val` is shadowed at any call site. Eliminates unconditional closure
-- | allocation on function entry and unlocks downstream ADT reuse.
tryInlineJoinPointLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineJoinPointLet lvl val body = case peel val of
  UncurriedAbs params rhs ->
    inlineJoin lvl val true (A.length params) rhs body
  _ -> case flattenAbs val of
    Just { arity, rhs } -> inlineJoin lvl val false arity rhs body
    Nothing -> Nothing

flattenAbs :: NeutralExpr -> Maybe { arity :: Int, rhs :: NeutralExpr }
flattenAbs e = case peel e of
  Abs ps body -> Just (go (NEA.length ps) body)
  _ -> Nothing
  where
  go n b = case peel b of
    Abs ps' b' -> go (n + NEA.length ps') b'
    _ -> { arity: n, rhs: b }

inlineJoin
  :: Level -> NeutralExpr -> Boolean -> Int -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
inlineJoin lvl val isUncurried arity rhs body =
  let
    uses = countLevel lvl body
    valFvs = freeLevels val
    allSaturated =
      if isUncurried then allUsesAreSaturatedUncurriedCalls lvl arity valFvs body
      else allUsesAreSaturatedCalls lvl arity valFvs body
  in
    if uses < 2 || uses > Budget.joinPointMaxUses then Nothing
    else if exprSize rhs > Budget.joinPointMaxNodes then Nothing
    else if hasUseInsideDeferredOrRec lvl body then Nothing
    else if not allSaturated then Nothing
    else Just
      (replaceJoinCalls lvl val isUncurried arity (max (maxLevel val) (maxLevel body) + 1) body)

-- | Preserve local lambdas invoked inside deferred effect loops (`EffectDefer`,
-- | `UncurriedEffectAbs`, `LetRec`), such as PBO-inlined `tailRecM` step
-- | functions consumed by `EffectLoops.TailRec.tryTranslateTailRecLet`.
hasUseInsideDeferredOrRec :: Level -> NeutralExpr -> Boolean
hasUseInsideDeferredOrRec target = go
  where
  go (NeutralExpr syntax) = case syntax of
    EffectDefer inner -> countLevel target inner > 0
    UncurriedEffectAbs params inner ->
      not (A.any (\(Tuple _ l) -> l == target) params) && countLevel target inner > 0
    LetRec l binds inner ->
      l /= target
        &&
          ( A.any (\(Tuple _ v) -> countLevel target v > 0) (NEA.toArray binds) ||
              countLevel target inner > 0
          )
    Let _ l v b -> go v || (l /= target && go b)
    EffectBind _ l v b -> go v || (l /= target && go b)
    Abs params b -> not (A.any (\(Tuple _ l) -> l == target) (NEA.toArray params)) && go b
    UncurriedAbs params b -> not (A.any (\(Tuple _ l) -> l == target) params) && go b
    other -> foldl (\acc child -> acc || go child) false other

replaceJoinCalls :: Level -> NeutralExpr -> Boolean -> Int -> Int -> NeutralExpr -> NeutralExpr
replaceJoinCalls target replacement isUncurried arity startBase expr =
  case runState (rewriteJoin target replacement isUncurried arity expr) startBase of
    Tuple res _ -> res

rewriteJoin :: Level -> NeutralExpr -> Boolean -> Int -> NeutralExpr -> State Int NeutralExpr
rewriteJoin target replacement isUncurried arity expr@(NeutralExpr syntax) = case syntax of
  UncurriedApp fn callArgs
    | isUncurried
    , Local _ l <- peel fn
    , l == target
    , A.length callArgs == arity -> do
        args' <- traverse (rewriteJoin target replacement isUncurried arity) callArgs
        freshRep <- freshenBindersM replacement
        pure (NeutralExpr (UncurriedApp freshRep args'))
  App _ _
    | not isUncurried
    , Tuple head callArgs <- collectFlatApps expr
    , Local _ l <- peel head
    , l == target
    , A.length callArgs >= arity -> do
        args' <- traverse (rewriteJoin target replacement isUncurried arity) callArgs
        freshRep <- freshenBindersM replacement
        case NEA.fromArray args' of
          Just neArgs -> pure (NeutralExpr (App freshRep neArgs))
          Nothing -> pure expr
  other -> traverseNonShadowed target (rewriteJoin target replacement isUncurried arity) other
