-- | Branch simplifications: constant-condition folding, identity constructor
-- | re-wrap elimination, identity branch collapsing, and single-use `Branch`
-- | application commutation.
module Phpurs.TastPass.Simplify.Branches
  ( commuteBranchApp
  , foldConstBranches
  , simplifyIdentityBranchRewraps
  , tryCollapseIdentityBranch
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder, LetFrame, local, peel, rewrapLetFrames)
import Phpurs.TastPass.Common.Scope (countLevel, freeLevels)
import Phpurs.TastPass.Simplify.Support (extractQualIdent)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

data BranchTarget
  = BranchFail NeutralExpr
  | BranchLam (Array LetFrame) Binder (Array Binder) NeutralExpr

-- | In a `Branch` arm guarded by `OpIsTag tag x`, replace an identity
-- | constructor re-wrap `Ctor(x.0, x.1, ...)` of the exact same `tag` with `x`.
simplifyIdentityBranchRewraps :: Array (Pair NeutralExpr) -> Maybe (Array (Pair NeutralExpr))
simplifyIdentityBranchRewraps pairs =
  let
    stepPair acc (Pair cond thenExpr) = case peel cond, peel thenExpr of
      PrimOp (Op1 (OpIsTag tag) subj), CtorSaturated ctorQual _ _ _ fields
        | Local mbId l <- peel subj
        , ctorQual == tag
        , A.all (\(Tuple i (Tuple _ f)) -> isFieldOf l i f) (A.mapWithIndex Tuple fields) ->
            { changed: true, out: A.snoc acc.out (Pair cond (NeutralExpr (Local mbId l))) }
      _, _ -> { changed: acc.changed, out: A.snoc acc.out (Pair cond thenExpr) }
    res = foldl stepPair { changed: false, out: [] } pairs
  in
    if res.changed then Just res.out else Nothing
  where
  isFieldOf target i f = case peel f of
    Accessor s (GetCtorField _ _ _ _ _ idx) -> idx == i && local target s
    _ -> false

-- | Collapse an identity branch:
-- | 1. 1-arm `if isTag C x then C else x` (for nullary constructor `C`) -> `x`.
-- | 2. 2-arm exhaustive closed-ADT `case x of C1 _ -> x; C2 _ -> x` -> `x`.
tryCollapseIdentityBranch :: Array (Pair NeutralExpr) -> NeutralExpr -> Maybe NeutralExpr
tryCollapseIdentityBranch pairs def = case pairs of
  [ Pair cond thenExpr ]
    | PrimOp (Op1 (OpIsTag tag) subj) <- peel cond
    , Local _ l1 <- peel subj
    , Local _ l2 <- peel def
    , l1 == l2
    , CtorSaturated ctorMod _ _ ctorName [] <- peel thenExpr
    , ctorMod == tag || unwrap ctorName == unwrap (extractQualIdent tag) ->
        Just def
  [ Pair c1 e1, Pair c2 e2 ]
    | PrimOp (Op1 (OpIsTag t1) s1) <- peel c1
    , PrimOp (Op1 (OpIsTag t2) s2) <- peel c2
    , Local _ l1 <- peel s1
    , Local _ l2 <- peel s2
    , l1 == l2
    , local l1 e1
    , local l1 e2
    , isKnownTwoCtorPair t1 t2 -> Just e1
  _ -> Nothing
  where
  isKnownTwoCtorPair a b = case a, b of
    Qualified (Just (ModuleName m1)) (Ident n1), Qualified (Just (ModuleName m2)) (Ident n2)
      | m1 == m2 && n1 /= n2 -> case m1 of
          "Data.Maybe" -> (n1 == "Just" || n1 == "Nothing") && (n2 == "Just" || n2 == "Nothing")
          "Data.Either" -> (n1 == "Left" || n1 == "Right") && (n2 == "Left" || n2 == "Right")
          "Data.List.Types" -> (n1 == "Cons" || n1 == "Nil") && (n2 == "Cons" || n2 == "Nil")
          "Data.Map.Internal" -> (n1 == "Node" || n1 == "Leaf") && (n2 == "Node" || n2 == "Leaf")
          _ -> false
    _, _ -> false

foldConstBranches :: Array (Pair NeutralExpr) -> NeutralExpr -> Maybe NeutralExpr
foldConstBranches pairs def = go false [] pairs
  where
  go changed kept remaining = case A.uncons remaining of
    Nothing ->
      if not changed then Nothing
      else case NEA.fromArray kept of
        Nothing -> Just def
        Just ne -> Just (NeutralExpr (Branch ne def))
    Just { head: p@(Pair cond arm), tail } -> case peel cond of
      Lit (LitBoolean false) -> go true kept tail
      Lit (LitBoolean true) -> case NEA.fromArray kept of
        Nothing -> Just arm
        Just ne -> Just (NeutralExpr (Branch ne arm))
      _ -> go changed (A.snoc kept p) tail

-- | Push a single-argument application into a `Branch` when every branch is
-- | either `Fail` or a lambda (possibly wrapped in `Let` bindings) and at most
-- | one branch actually uses the applied argument. This avoids code duplication
-- | while eliminating continuation closures in monadic `Either`/`Maybe` binds.
commuteBranchApp :: NeutralExpr -> NEA.NonEmptyArray NeutralExpr -> Maybe NeutralExpr
commuteBranchApp fn args = case NEA.toArray args of
  [ arg ] -> case peel fn of
    Branch pairs def -> do
      parsedPairs <- traverse (\(Pair cond body) -> { cond, target: _ } <$> classifyBranch body)
        pairs
      parsedDef <- classifyBranch def
      let allTargets = A.snoc (map _.target (NEA.toArray parsedPairs)) parsedDef
      let usedCount = A.length (A.filter targetUsesParam allTargets)
      if usedCount > 1 then Nothing
      else
        let
          argFvs = freeLevels arg
          captureSafe = A.all (targetCaptureSafe argFvs) allTargets
        in
          if not captureSafe then Nothing
          else
            let
              newPairs = map (\p -> Pair p.cond (applyBranchTarget arg p.target)) parsedPairs
            in
              Just (NeutralExpr (Branch newPairs (applyBranchTarget arg parsedDef)))
    _ -> Nothing
  _ -> Nothing

classifyBranch :: NeutralExpr -> Maybe BranchTarget
classifyBranch = go []
  where
  go frames e = case peel e of
    Fail _ -> Just (BranchFail (rewrapLetFrames frames e))
    Let ident lvl val inner -> go (A.snoc frames { ident, level: lvl, value: val }) inner
    Abs params body ->
      let
        { head, tail } = NEA.uncons params
      in
        Just (BranchLam frames head tail body)
    _ -> Nothing

targetUsesParam :: BranchTarget -> Boolean
targetUsesParam = case _ of
  BranchFail _ -> false
  BranchLam _ (Tuple _ lvl) _ body -> countLevel lvl body > 0

targetCaptureSafe :: Set Level -> BranchTarget -> Boolean
targetCaptureSafe argFvs = case _ of
  BranchFail _ -> true
  BranchLam frames (Tuple _ lvl) _ body ->
    countLevel lvl body == 0
      || Set.isEmpty (Set.intersection argFvs (Set.fromFoldable (map _.level frames)))

applyBranchTarget :: NeutralExpr -> BranchTarget -> NeutralExpr
applyBranchTarget arg = case _ of
  BranchFail e -> e
  BranchLam frames (Tuple mbId lvl) restParams body ->
    let
      body' = case NEA.fromArray restParams of
        Just rem -> NeutralExpr (Abs rem body)
        Nothing -> body
    in
      if countLevel lvl body == 0 then
        rewrapLetFrames frames body'
      else
        rewrapLetFrames frames (NeutralExpr (Let mbId lvl arg body'))
