-- | Branch simplifications: identity constructor re-wrap elimination,
-- | single-use `Branch` application commutation, and bounded `Let`-`Branch`
-- | case-of-case commutation.
module Phpurs.TastPass.Simplify.Branches
  ( commuteBranchApp
  , foldConstBranches
  , simplifyIdentityBranchRewraps
  , tryCollapseIdentityBranch
  , tryCommuteLetBranch
  ) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Simplify.Scope
  ( countLevel
  , freeLevels
  , freshLevel
  , freshenBindersM
  , maxLevel
  , renameLevel
  )
import Phpurs.TastPass.Simplify.Support
  ( LetFrame
  , exprSize
  , isLocalLevel
  , peel
  , rewrapLetFrames
  )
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
  | BranchLam (Array LetFrame) (Tuple (Maybe Ident) Level) (Array (Tuple (Maybe Ident) Level))
      NeutralExpr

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
    Accessor s (GetCtorField _ _ _ _ _ idx) -> idx == i && isLocalLevel target s
    _ -> false

-- | Collapse an exhaustive 2-arm closed-ADT branch where both arms return the
-- | scrutinee local unchanged (e.g. `case x of Left _ -> x; Right _ -> x`).
tryCollapseIdentityBranch :: Array (Pair NeutralExpr) -> Maybe NeutralExpr
tryCollapseIdentityBranch = case _ of
  [ Pair c1 e1, Pair c2 e2 ]
    | PrimOp (Op1 (OpIsTag t1) s1) <- peel c1
    , PrimOp (Op1 (OpIsTag t2) s2) <- peel c2
    , Local _ l1 <- peel s1
    , Local _ l2 <- peel s2
    , l1 == l2
    , isLocalLevel l1 e1
    , isLocalLevel l1 e2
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
commuteBranchApp :: NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
commuteBranchApp fn args = case args of
  [ arg ] -> case peel fn of
    Branch pairs def -> do
      parsedPairs <- traverseBranchPairs (NEA.toArray pairs)
      parsedDef <- classifyBranch def
      let allTargets = A.snoc (map _.target parsedPairs) parsedDef
      let usedCount = A.length (A.filter targetUsesParam allTargets)
      if usedCount > 1 then Nothing
      else
        let
          argFvs = freeLevels arg
          captureSafe = A.all (targetCaptureSafe argFvs) allTargets
        in
          if not captureSafe then Nothing
          else do
            newPairsArr <- pure
              (map (\p -> Pair p.cond (applyBranchTarget arg p.target)) parsedPairs)
            newPairs <- NEA.fromArray newPairsArr
            pure (NeutralExpr (Branch newPairs (applyBranchTarget arg parsedDef)))
    _ -> Nothing
  _ -> Nothing

traverseBranchPairs
  :: Array (Pair NeutralExpr) -> Maybe (Array { cond :: NeutralExpr, target :: BranchTarget })
traverseBranchPairs arr = go arr []
  where
  go xs acc = case A.uncons xs of
    Nothing -> Just acc
    Just { head: Pair cond body, tail } -> case classifyBranch body of
      Just target -> go tail (A.snoc acc { cond, target })
      Nothing -> Nothing

classifyBranch :: NeutralExpr -> Maybe BranchTarget
classifyBranch = go []
  where
  go frames e = case peel e of
    Fail _ -> Just (BranchFail (rewrapLetFrames frames e))
    Let ident lvl val inner -> go (A.snoc frames { ident, level: lvl, value: val }) inner
    Abs params body -> case A.uncons (NEA.toArray params) of
      Just { head, tail } -> Just (BranchLam frames head tail body)
      Nothing -> Nothing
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

-- | Bounded, zero-duplication case-of-case on `let x = Branch ... in Branch ...`:
-- | when `body` scrutinizes `x` solely by constructor tag (`OpIsTag`) and at
-- | least one leaf of `val` produces a known `CtorSaturated` (or `Fail`), push
-- | each leaf's matching arm into `val` provided no arm with `exprSize > 18` is
-- | duplicated and at most one unknown-tag leaf retains the full `body`.
tryCommuteLetBranch :: Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryCommuteLetBranch ident lvl val body = case peel val, peel body of
  Branch _ _, Branch bodyPairs bodyDef | countLevel lvl body > 0 ->
    case extractBodyTagArms lvl (NEA.toArray bodyPairs) of
      Nothing -> Nothing
      Just tagArms ->
        let
          allArms = A.snoc (map _.arm tagArms) bodyDef
          armSizes = map exprSize allArms
          ctx =
            { ident
            , lvl
            , body
            , bodyDef
            , bodyFvs: freeLevels body
            , tagArms
            , allArms
            }
          stats = analyzeBranchVal ctx 3 Map.empty val
          noBlowup = A.all
            ( \(Tuple idx sz) ->
                let
                  uses =
                    ( case Map.lookup idx stats.armCounts of
                        Just n -> n
                        Nothing -> 0
                    ) + stats.unknownLeaves
                in
                  uses <= 1 || sz <= 18
            )
            (A.mapWithIndex Tuple armSizes)
        in
          if
            stats.knownLeaves >= 1
              && stats.unknownLeaves <= 1
              && stats.totalLeaves <= 8
              && noBlowup then
            let
              startBase = max (maxLevel val) (maxLevel body) + 1
              Tuple rewritten _ = runState (rewriteBranchVal ctx 3 Map.empty val) startBase
            in
              Just rewritten
          else Nothing
  _, _ -> Nothing

extractBodyTagArms :: Level -> Array (Pair NeutralExpr) -> Maybe (Array TagArm)
extractBodyTagArms target pairs = go pairs []
  where
  go xs acc = case A.uncons xs of
    Nothing -> Just acc
    Just { head: Pair cond arm, tail } -> case peel cond of
      PrimOp (Op1 (OpIsTag tag) subj) | isLocalLevel target subj ->
        go tail (A.snoc acc { tag, arm })
      _ -> Nothing

matchArmIdx :: Array TagArm -> Qualified Ident -> Int
matchArmIdx tagArms qual = case A.findIndex (\a -> a.tag == qual) tagArms of
  Just idx -> idx
  Nothing -> A.length tagArms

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
  CtorSaturated qual _ _ _ _ -> knownLeafStat (matchArmIdx ctx.tagArms qual)
  Local _ l | Just qual <- Map.lookup l knownTags -> knownLeafStat (matchArmIdx ctx.tagArms qual)
  _ ->
    { knownLeaves: 0, unknownLeaves: 1, totalLeaves: 1, armCounts: Map.empty }
  where
  knownLeafStat idx =
    { knownLeaves: 1, unknownLeaves: 0, totalLeaves: 1, armCounts: Map.insert idx 1 Map.empty }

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
  CtorSaturated qual _ _ _ _ -> bindKnownArm qual
  Local _ l | Just qual <- Map.lookup l knownTags -> bindKnownArm qual
  _ -> bindBranchLeafM ctx e ctx.body
  where
  bindKnownArm qual =
    let
      idx = matchArmIdx ctx.tagArms qual
      chosenArm = case A.index ctx.allArms idx of
        Just arm -> arm
        Nothing -> ctx.bodyDef
    in
      bindBranchLeafM ctx e chosenArm
