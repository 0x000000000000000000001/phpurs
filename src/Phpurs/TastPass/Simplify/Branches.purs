-- | Branch simplifications: constant-condition folding, identity constructor
-- | re-wrap elimination, identity branch collapsing, and single-use `Branch`
-- | application commutation.
module Phpurs.TastPass.Simplify.Branches
  ( commuteAppBranchArg
  , commuteBranchApp
  , foldConstBranches
  , liftLetOutOfLocalAppArg
  , simplifyIdentityBranchRewraps
  , tryCollapseIdentityBranch
  , tryFuseSameShapeRecordBranch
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
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , LetFrame
  , collectFlatApps
  , local
  , peel
  , rewrapLetFrames
  )
import Phpurs.TastPass.Common.Scope (freeLevels, hasFreeLevel, maxLevel)
import Phpurs.TastPass.Simplify.DataElim (matchCtorVal)
import Phpurs.TastPass.Simplify.Support (exprSizeCap, extractQualIdent, isStrictAtomicPure)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

data BranchTarget
  = BranchFail NeutralExpr
  | BranchLam (Array LetFrame) Binder (Array Binder) NeutralExpr Boolean

-- | In a `Branch` arm guarded by `OpIsTag tag x`, replace an identity
-- | constructor re-wrap `Ctor(x.0, x.1, ...)` of the exact same `tag` with `x`.
simplifyIdentityBranchRewraps :: Array (Pair NeutralExpr) -> Maybe (Array (Pair NeutralExpr))
simplifyIdentityBranchRewraps pairs =
  let
    stepPair acc (Pair cond thenExpr) = case peel cond, matchCtorVal thenExpr of
      PrimOp (Op1 (OpIsTag tag) subj), Just { qual: ctorQual, fields }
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

-- | Push an application into a `Branch`:
-- | 1. When all applied arguments are zero-cost strict atoms (`Local`, scalar
-- |    literals, `unit`, etc.) and at least one branch arm exposes a reducible
-- |    callable (`Abs`, `UncurriedAbs`, `const`, or nested `Branch`), distribute
-- |    the application across all non-`Fail` arms (no re-evaluation or code
-- |    duplication of arguments).
-- | 2. Otherwise, for a single non-atomic argument, push it in when every arm is
-- |    `Fail` or a lambda and at most one arm uses the argument.
commuteBranchApp :: NeutralExpr -> NEA.NonEmptyArray NeutralExpr -> Maybe NeutralExpr
commuteBranchApp fn args = case peel fn of
  Branch pairs def
    | NEA.length pairs <= Budget.caseOfCaseMaxAlts
    , NEA.all isStrictAtomicPure args
    , branchHasReducibleCallable pairs def ->
        Just
          ( NeutralExpr
              ( Branch
                  (map (\(Pair cond body) -> Pair cond (applyAtomicArm body args)) pairs)
                  (applyAtomicArm def args)
              )
          )
  Branch pairs def
    | [ arg ] <- NEA.toArray args -> do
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

branchHasReducibleCallable :: NEA.NonEmptyArray (Pair NeutralExpr) -> NeutralExpr -> Boolean
branchHasReducibleCallable pairs def =
  isReducibleCallable def || NEA.any (\(Pair _ b) -> isReducibleCallable b) pairs

isReducibleCallable :: NeutralExpr -> Boolean
isReducibleCallable e = case peel e of
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  Let _ _ _ body -> isReducibleCallable body
  Branch ps d -> branchHasReducibleCallable ps d
  App _ _ -> case peel (let Tuple h _ = collectFlatApps e in h) of
    Var (Qualified (Just (ModuleName "Data.Function")) (Ident "const")) -> true
    _ -> false
  _ -> false

applyAtomicArm :: NeutralExpr -> NEA.NonEmptyArray NeutralExpr -> NeutralExpr
applyAtomicArm arm args = case peel arm of
  Fail _ -> arm
  _ -> NeutralExpr (App arm args)

classifyBranch :: NeutralExpr -> Maybe BranchTarget
classifyBranch = go []
  where
  go frames e = case peel e of
    Fail _ -> Just (BranchFail (rewrapLetFrames frames e))
    Let ident lvl val inner -> go (A.snoc frames { ident, level: lvl, value: val }) inner
    Abs params body ->
      let
        { head, tail } = NEA.uncons params
        Tuple _ lvl = head
      in
        Just (BranchLam frames head tail body (hasFreeLevel lvl body))
    _ -> Nothing

targetUsesParam :: BranchTarget -> Boolean
targetUsesParam = case _ of
  BranchFail _ -> false
  BranchLam _ _ _ _ used -> used

targetCaptureSafe :: Set Level -> BranchTarget -> Boolean
targetCaptureSafe argFvs = case _ of
  BranchFail _ -> true
  BranchLam frames _ _ _ used ->
    not used
      || Set.isEmpty (Set.intersection argFvs (Set.fromFoldable (map _.level frames)))

applyBranchTarget :: NeutralExpr -> BranchTarget -> NeutralExpr
applyBranchTarget arg = case _ of
  BranchFail e -> e
  BranchLam frames (Tuple mbId lvl) restParams body used ->
    let
      body' = case NEA.fromArray restParams of
        Just rem -> NeutralExpr (Abs rem body)
        Nothing -> body
    in
      if not used then
        rewrapLetFrames frames body'
      else
        rewrapLetFrames frames (NeutralExpr (Let mbId lvl arg body'))

-- | Merge a 2-arm pure `Branch [Pair cond (LitRecord ps1)] (LitRecord ps2)`
-- | whose records have identical keys in order and cheap pure field values into
-- | a single `LitRecord` with per-field branches (collapsing equal fields and
-- | binding `cond` once when non-atomic and multiple fields differ).
tryFuseSameShapeRecordBranch
  :: Array (Pair NeutralExpr) -> NeutralExpr -> Maybe NeutralExpr
tryFuseSameShapeRecordBranch pairs def = case pairs, peel def of
  [ Pair cond thenExpr ], Lit (LitRecord ps2)
    | Lit (LitRecord ps1) <- peel thenExpr
    , not (A.null ps1)
    , A.length ps1 == A.length ps2
    , A.length ps1 <= Budget.scalarizeMaxLeafPaths
    , isCheapPureBranchExpr cond
    , A.all
        ( \(Tuple (Prop k1 v1) (Prop k2 v2)) -> k1 == k2 && isCheapPureBranchExpr v1 &&
            isCheapPureBranchExpr v2
        )
        (A.zip ps1 ps2) ->
        let
          zipped = A.zip ps1 ps2
          diffCount = A.length
            (A.filter (\(Tuple (Prop _ v1) (Prop _ v2)) -> not (eqAtomExpr v1 v2)) zipped)
          needLet = diffCount > 1 && not (isStrictAtomicPure cond)
          condLvl = Level (max (maxLevel cond) (max (maxLevel thenExpr) (maxLevel def)) + 1)
          condRef = if needLet then NeutralExpr (Local Nothing condLvl) else cond
          merged = map
            ( \(Tuple (Prop k v1) (Prop _ v2)) ->
                if eqAtomExpr v1 v2 then Prop k v1
                else Prop k (NeutralExpr (Branch (NEA.singleton (Pair condRef v1)) v2))
            )
            zipped
          recExpr = NeutralExpr (Lit (LitRecord merged))
        in
          Just (if needLet then NeutralExpr (Let Nothing condLvl cond recExpr) else recExpr)
  _, _ -> Nothing

isCheapPureBranchExpr :: NeutralExpr -> Boolean
isCheapPureBranchExpr expr = exprSizeCap 17 expr <= 16 && go expr
  where
  go e = case peel e of
    Lit (LitInt _) -> true
    Lit (LitNumber _) -> true
    Lit (LitString _) -> true
    Lit (LitChar _) -> true
    Lit (LitBoolean _) -> true
    Local _ _ -> true
    PrimUndefined -> true
    Accessor target (GetProp _) -> go target
    Accessor target (GetCtorField _ _ _ _ _ _) -> go target
    PrimOp (Op1 _ a) -> go a
    PrimOp (Op2 op a b) -> isSafeOp op b && go a && go b
    Branch ps d -> A.all (\(Pair c b) -> go c && go b) (NEA.toArray ps) && go d
    _ -> false
  isSafeOp op rhs = case op of
    OpIntNum OpDivide -> nonZero rhs
    OpIntNum OpMod -> nonZero rhs
    _ -> true
  nonZero e = case peel e of
    Lit (LitInt k) -> k /= 0
    _ -> false

eqAtomExpr :: NeutralExpr -> NeutralExpr -> Boolean
eqAtomExpr a b = case peel a, peel b of
  Lit (LitBoolean x), Lit (LitBoolean y) -> x == y
  Lit (LitInt x), Lit (LitInt y) -> x == y
  Lit (LitString x), Lit (LitString y) -> x == y
  Lit (LitChar x), Lit (LitChar y) -> x == y
  Local _ l1, Local _ l2 -> l1 == l2
  _, _ -> false

-- | Push a direct local call `f a0 ... (Branch ps d) ... ak` into the `Branch`
-- | argument when earlier args are cheap/pure (hoisted into `Let`s if non-atomic)
-- | and later args are strict pure atoms, exposing direct tail-call jumps.
commuteAppBranchArg
  :: Boolean -> NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
commuteAppBranchArg isUncurried fn args = case peel fn of
  Local _ _ -> do
    idx <- A.findIndex isBranchExpr args
    branchArg <- A.index args idx
    case peel branchArg of
      Branch pairs def
        | NEA.length pairs <= Budget.caseOfCaseMaxAlts
        , A.all isCheapPureBranchExpr (A.take idx args)
        , A.all isStrictAtomicPure (A.drop (idx + 1) args) ->
            let
              startLvl = max (maxLevel fn) (foldl (\m a -> max m (maxLevel a)) 0 args) + 1
              hoisted = hoistEarlierArgs startLvl (A.take idx args)
              afterArgs = A.drop (idx + 1) args
              mkCall arm = case peel arm of
                Fail _ -> arm
                _ ->
                  let
                    fullArgs = hoisted.refs <> [ arm ] <> afterArgs
                  in
                    if isUncurried then NeutralExpr (UncurriedApp fn fullArgs)
                    else case NEA.fromArray fullArgs of
                      Just nea -> NeutralExpr (App fn nea)
                      Nothing -> arm
              pushed = NeutralExpr
                (Branch (map (\(Pair c b) -> Pair c (mkCall b)) pairs) (mkCall def))
            in
              Just (rewrapLetFrames hoisted.frames pushed)
      _ -> Nothing
  _ -> Nothing
  where
  isBranchExpr e = case peel e of
    Branch _ _ -> true
    _ -> false

hoistEarlierArgs
  :: Int
  -> Array NeutralExpr
  -> { next :: Int, frames :: Array LetFrame, refs :: Array NeutralExpr }
hoistEarlierArgs lvl0 = foldl step { next: lvl0, frames: [], refs: [] }
  where
  step acc a
    | isStrictAtomicPure a = acc { refs = A.snoc acc.refs a }
    | otherwise =
        let
          l = Level acc.next
        in
          { next: acc.next + 1
          , frames: A.snoc acc.frames { ident: Nothing, level: l, value: a }
          , refs: A.snoc acc.refs (NeutralExpr (Local Nothing l))
          }

-- | Lift a `Let` frame out of a local call's argument when earlier args are
-- | cheap/pure (hoisted into `Let`s if non-atomic so left-to-right evaluation
-- | order is preserved) and the binder does not capture `fn` or sibling args.
liftLetOutOfLocalAppArg
  :: Boolean -> NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
liftLetOutOfLocalAppArg isUncurried fn args = case peel fn of
  Local _ fnLvl -> do
    idx <- A.findIndex isLetExpr args
    if not (A.all isCheapPureBranchExpr (A.take idx args)) then Nothing
    else do
      arg <- A.index args idx
      case peel arg of
        Let ident lvl val inner
          | lvl /= fnLvl
          , not (A.any (\(Tuple i a) -> i /= idx && hasFreeLevel lvl a) (A.mapWithIndex Tuple args)) ->
              do
                let startLvl = max (maxLevel fn) (foldl (\m a -> max m (maxLevel a)) 0 args) + 1
                let hoisted = hoistEarlierArgs startLvl (A.take idx args)
                let args' = hoisted.refs <> [ inner ] <> A.drop (idx + 1) args
                call' <-
                  if isUncurried then Just (NeutralExpr (UncurriedApp fn args'))
                  else NeutralExpr <<< App fn <$> NEA.fromArray args'
                Just (rewrapLetFrames hoisted.frames (NeutralExpr (Let ident lvl val call')))
        _ -> Nothing
  _ -> Nothing
  where
  isLetExpr e = case peel e of
    Let _ _ _ _ -> true
    _ -> false
