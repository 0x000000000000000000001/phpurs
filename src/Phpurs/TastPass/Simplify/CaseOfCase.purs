-- | Bounded, zero-duplication case-of-case commutation for `let x = Branch ...
-- | in Branch ...` when the body scrutinizes `x` solely by constructor tag.
module Phpurs.TastPass.Simplify.CaseOfCase (tryCommuteLetBranch) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (local, peel)
import Phpurs.TastPass.Common.Scope (freeLevels, hasFreeLevel, maxLevel, renameLevel)
import Phpurs.TastPass.Simplify.DataElim (matchCtorVal)
import Phpurs.TastPass.Simplify.Scope (freshLevel, freshenBindersM)
import Phpurs.TastPass.Simplify.Support (exprSizeCap)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

type TagArm = { tag :: Qualified Ident, arm :: NeutralExpr }

type BranchStats =
  { knownLeaves :: Int
  , unknownLeaves :: Int
  , totalLeaves :: Int
  , armCounts :: Map Int Int
  }

type BranchRewriteCtx =
  { ident :: Maybe Ident
  , lvl :: Level
  , body :: NeutralExpr
  , bodyDef :: NeutralExpr
  , bodyFvs :: Set Level
  , tagArms :: Array TagArm
  , allArms :: Array NeutralExpr
  }

-- | Bounded, zero-duplication case-of-case on `let x = Branch ... in Branch ...`:
-- | when `body` scrutinizes `x` solely by constructor tag (`OpIsTag`) and at
-- | least one leaf of `val` produces a known `CtorSaturated` (or `Fail`), push
-- | each leaf's matching arm into `val` provided no arm larger than
-- | `Budget.caseOfCaseMaxNodes` is duplicated and at most one unknown-tag leaf
-- | retains the full `body`.
tryCommuteLetBranch :: Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryCommuteLetBranch ident lvl val body = case peel val, peel body of
  Branch _ _, Branch bodyPairs bodyDef -> do
    tagArms <- extractBodyTagArms lvl (NEA.toArray bodyPairs)
    if not (hasFreeLevel lvl body) then Nothing
    else
      let
        allArms = A.snoc (map _.arm tagArms) bodyDef
        armSizes = map (exprSizeCap (Budget.caseOfCaseMaxNodes + 1)) allArms
        ctx = { ident, lvl, body, bodyDef, bodyFvs: freeLevels body, tagArms, allArms }
        stats = analyzeBranchVal ctx Budget.caseOfCaseMaxArms Map.empty val
        noBlowup = A.all
          ( \(Tuple idx sz) ->
              let
                uses = fromMaybe 0 (Map.lookup idx stats.armCounts) + stats.unknownLeaves
              in
                uses <= 1 || sz <= Budget.caseOfCaseMaxNodes
          )
          (A.mapWithIndex Tuple armSizes)
      in
        if
          stats.knownLeaves >= 1
            && stats.unknownLeaves <= 1
            && stats.totalLeaves <= Budget.caseOfCaseMaxAlts
            && noBlowup then
          let
            startBase = max (maxLevel val) (maxLevel body) + 1
            Tuple rewritten _ =
              runState (rewriteBranchVal ctx Budget.caseOfCaseMaxArms Map.empty val) startBase
          in
            Just rewritten
        else Nothing
  _, _ -> Nothing

extractBodyTagArms :: Level -> Array (Pair NeutralExpr) -> Maybe (Array TagArm)
extractBodyTagArms target = traverse \(Pair cond arm) -> case peel cond of
  PrimOp (Op1 (OpIsTag tag) subj) | local target subj -> Just { tag, arm }
  _ -> Nothing

matchArmIdx :: Array TagArm -> Qualified Ident -> Int
matchArmIdx tagArms qual = fromMaybe (A.length tagArms) (A.findIndex (\a -> a.tag == qual) tagArms)

mergeBranchStats :: BranchStats -> BranchStats -> BranchStats
mergeBranchStats a b =
  { knownLeaves: a.knownLeaves + b.knownLeaves
  , unknownLeaves: a.unknownLeaves + b.unknownLeaves
  , totalLeaves: a.totalLeaves + b.totalLeaves
  , armCounts: Map.unionWith (+) a.armCounts b.armCounts
  }

extendKnownTags
  :: Map Level (Qualified Ident) -> NeutralExpr -> Map Level (Qualified Ident)
extendKnownTags knownTags cond = case peel cond of
  PrimOp (Op1 (OpIsTag tag) subj)
    | Local _ l <- peel subj -> Map.insert l tag knownTags
  _ -> knownTags

analyzeBranchVal
  :: BranchRewriteCtx -> Int -> Map Level (Qualified Ident) -> NeutralExpr -> BranchStats
analyzeBranchVal ctx depth knownTags e = case peel e of
  Branch ps d | depth > 0 ->
    let
      pairStats = map
        (\(Pair c b) -> analyzeBranchVal ctx (depth - 1) (extendKnownTags knownTags c) b)
        (NEA.toArray ps)
      defStat = analyzeBranchVal ctx (depth - 1) knownTags d
    in
      foldl mergeBranchStats defStat pairStats
  Let _ l _ b
    | depth > 0
    , l /= ctx.lvl
    , not (Set.member l ctx.bodyFvs) ->
        analyzeBranchVal ctx (depth - 1) (Map.delete l knownTags) b
  Fail _ ->
    { knownLeaves: 0, unknownLeaves: 0, totalLeaves: 1, armCounts: Map.empty }
  Local _ l | Just qual <- Map.lookup l knownTags -> knownLeafStat (matchArmIdx ctx.tagArms qual)
  _ | Just qual <- matchKnownTag e -> knownLeafStat (matchArmIdx ctx.tagArms qual)
  _ ->
    { knownLeaves: 0, unknownLeaves: 1, totalLeaves: 1, armCounts: Map.empty }
  where
  knownLeafStat idx =
    { knownLeaves: 1, unknownLeaves: 0, totalLeaves: 1, armCounts: Map.insert idx 1 Map.empty }

matchKnownTag :: NeutralExpr -> Maybe (Qualified Ident)
matchKnownTag e = case matchCtorVal e of
  Just { qual } -> Just qual
  Nothing -> case peel e of
    Var q@(Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> Just q
    Var q@(Qualified (Just (ModuleName "Data.List.Types")) (Ident "Nil")) -> Just q
    _ -> Nothing

bindBranchLeafM :: BranchRewriteCtx -> NeutralExpr -> NeutralExpr -> State Int NeutralExpr
bindBranchLeafM ctx leaf targetExpr = do
  lvl' <- freshLevel
  target' <- freshenBindersM (renameLevel ctx.lvl lvl' targetExpr)
  pure (NeutralExpr (Let ctx.ident lvl' leaf target'))

rewriteBranchVal
  :: BranchRewriteCtx -> Int -> Map Level (Qualified Ident) -> NeutralExpr -> State Int NeutralExpr
rewriteBranchVal ctx depth knownTags e = case peel e of
  Branch ps d | depth > 0 -> do
    ps' <- traverse
      (\(Pair c b) -> Pair c <$> rewriteBranchVal ctx (depth - 1) (extendKnownTags knownTags c) b)
      ps
    d' <- rewriteBranchVal ctx (depth - 1) knownTags d
    pure (NeutralExpr (Branch ps' d'))
  Let id2 l2 v2 b2
    | depth > 0
    , l2 /= ctx.lvl
    , not (Set.member l2 ctx.bodyFvs) -> do
        b2' <- rewriteBranchVal ctx (depth - 1) (Map.delete l2 knownTags) b2
        pure (NeutralExpr (Let id2 l2 v2 b2'))
  Fail _ -> pure e
  Local _ l | Just qual <- Map.lookup l knownTags -> bindKnownArm qual
  _ | Just qual <- matchKnownTag e -> bindKnownArm qual
  _ -> bindBranchLeafM ctx e ctx.body
  where
  bindKnownArm qual =
    let
      chosenArm = fromMaybe ctx.bodyDef (A.index ctx.allArms (matchArmIdx ctx.tagArms qual))
    in
      bindBranchLeafM ctx e chosenArm
