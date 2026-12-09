-- | Bounded beta-reduction of small non-recursive local join-point lambdas
-- | (for example PBO pattern-match join closures called in 2..3 branches).
module Phpurs.TastPass.Simplify.JoinPoint
  ( tryInlineJoinPointLet
  ) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Simplify.Scope
  ( allUsesAreSaturatedCalls
  , countLevel
  , freeLevels
  , freshenBindersM
  , maxLevel
  , traverseNonShadowed
  )
import Phpurs.TastPass.Simplify.Support (exprSize, peel)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

-- | Inline `let j = \ps -> rhs in body` when `j` is called 2..joinPointMaxUses
-- | times in saturated call position, `rhs` is compact, and no free variable of
-- | `val` is shadowed at any call site. Eliminates unconditional closure
-- | allocation on function entry and unlocks downstream ADT reuse.
tryInlineJoinPointLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineJoinPointLet lvl val body = case peel val of
  Abs params rhs ->
    inlineJoin lvl val (NEA.length params) rhs body
  _ -> Nothing

inlineJoin :: Level -> NeutralExpr -> Int -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
inlineJoin lvl val arity rhs body =
  let
    uses = countLevel lvl body
    valFvs = freeLevels val
  in
    if uses < 2 || uses > Budget.joinPointMaxUses then Nothing
    else if exprSize rhs > Budget.joinPointMaxNodes then Nothing
    else if not (allUsesAreSaturatedCalls lvl arity valFvs body) then Nothing
    else Just (replaceJoinCalls lvl val arity (max (maxLevel val) (maxLevel body) + 1) body)

replaceJoinCalls :: Level -> NeutralExpr -> Int -> Int -> NeutralExpr -> NeutralExpr
replaceJoinCalls target replacement arity startBase expr =
  case runState (rewriteJoin target replacement arity expr) startBase of
    Tuple res _ -> res

rewriteJoin :: Level -> NeutralExpr -> Int -> NeutralExpr -> State Int NeutralExpr
rewriteJoin target replacement arity (NeutralExpr syntax) = case syntax of
  App fn callArgs
    | Local _ l <- peel fn
    , l == target
    , NEA.length callArgs >= arity -> do
        args' <- traverse (rewriteJoin target replacement arity) callArgs
        freshRep <- freshenBindersM replacement
        pure (NeutralExpr (App freshRep args'))
  other -> traverseNonShadowed target (rewriteJoin target replacement arity) other
