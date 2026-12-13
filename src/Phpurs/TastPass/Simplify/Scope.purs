-- | Simplification-specific scope helpers: binder freshening, saturation
-- | predicates, atomic safety checks, and linear-time single-occurrence descent.
module Phpurs.TastPass.Simplify.Scope
  ( module ReExports
  , module FreshenExports
  , SpineHooks
  , UniqueConfig
  , UniqueResult
  , UniqueStep(..)
  , allUsesAreSaturatedCalls
  , allUsesAreSaturatedUncurriedCalls
  , isAtomicSafe
  , replaceUniqueOccurrence
  , traverseChangedNonShadowed
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (any)
import Data.Maybe (Maybe(..), maybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (collectFlatApps, peel)
import Phpurs.TastPass.Common.Scope (hasFreeLevel) as ReExports
import Phpurs.TastPass.Common.Scope
  ( allNonShadowedTracking
  , anyNonShadowed
  , bindsLevel
  , hasFreeLevel
  )
import Phpurs.TastPass.Common.ScopeWalk
  ( anyBindsLevel
  , anyBindsLevelNea
  , anyInLevelSet
  , anyInLevelSetNea
  )
import Phpurs.TastPass.Simplify.Freshen (freshLevel, freshenAbsM, freshenBindersM) as FreshenExports
import PureScript.Backend.Optimizer.CoreFn (Ident, Literal(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

allUsesAreSaturatedCalls :: Level -> Int -> Set Level -> NeutralExpr -> Boolean
allUsesAreSaturatedCalls target minArity repFvs = go false
  where
  go shadowed expr@(NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App _ _
      | Tuple head callArgs <- collectFlatApps expr
      , Local _ l <- peel head
      , l == target ->
          not shadowed && A.length callArgs >= minArity && A.all (go shadowed) callArgs
    other -> allNonShadowedTracking target repFvs shadowed go other

allUsesAreSaturatedUncurriedCalls :: Level -> Int -> Set Level -> NeutralExpr -> Boolean
allUsesAreSaturatedUncurriedCalls target exactArity repFvs = go false
  where
  go shadowed (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    UncurriedApp fn callArgs
      | Local _ l <- peel fn
      , l == target ->
          not shadowed && A.length callArgs == exactArity && A.all (go shadowed) callArgs
    other -> allNonShadowedTracking target repFvs shadowed go other

isAtomicSafe :: NeutralExpr -> NeutralExpr -> Boolean
isAtomicSafe e body = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitChar _) -> true
  Lit (LitString _) -> true
  Local _ l -> not (bindsLevel l body)
  _ -> false

-- | Callbacks for incremental spine re-simplification after inlining into an
-- | already-simplified body: `simplifySite` simplifies each newly substituted
-- | call redex, while `stepAncestor` runs one local `step` on each ancestor
-- | whose child changed (leaving untouched sibling subtrees unvisited).
type SpineHooks =
  { simplifySite :: NeutralExpr -> NeutralExpr
  , stepAncestor :: NeutralExpr -> NeutralExpr
  }

-- | Result of descending to the unique free occurrence of a `Level`:
-- | - `NotFound`: 0 free occurrences in this subtree.
-- | - `Replaced x`: the unique occurrence was found and rewritten to `x`.
-- | - `Blocked`: an occurrence was found inside a disallowed or capturing scope.
data UniqueStep a
  = NotFound
  | Replaced a
  | Blocked

type UniqueResult = UniqueStep NeutralExpr

type UniqueConfig =
  { target :: Level
  , repFvs :: Set Level
  , crossEffectBind :: Boolean
  , crossPureOps :: Boolean
  , crossAbs :: Boolean
  , onApp ::
      (NeutralExpr -> UniqueResult)
      -> NeutralExpr
      -> NeutralExpr
      -> NEA.NonEmptyArray NeutralExpr
      -> Maybe UniqueResult
  , onUncurriedApp ::
      NeutralExpr -> Array NeutralExpr -> Maybe UniqueResult
  , onRebuilt :: NeutralExpr -> NeutralExpr
  }

-- | Linear-time descent to a single free occurrence of `cfg.target` (precondition:
-- | `countLevel cfg.target root == 1`). Visits every AST node at most once instead
-- | of re-counting subtrees at each ancestor.
replaceUniqueOccurrence :: UniqueConfig -> NeutralExpr -> Maybe NeutralExpr
replaceUniqueOccurrence cfg root = case descendUnique cfg root of
  Replaced e -> Just e
  _ -> Nothing

descendUnique :: UniqueConfig -> NeutralExpr -> UniqueResult
descendUnique cfg expr@(NeutralExpr syntax) = case syntax of
  Local _ l -> if l == cfg.target then Blocked else NotFound
  App fn args -> case cfg.onApp go expr fn args of
    Just res -> res
    Nothing -> goBinary go (\f a -> rebuilt (NeutralExpr (App f a))) fn args (goNea go)
  UncurriedApp fn args -> case cfg.onUncurriedApp fn args of
    Just res -> res
    Nothing -> goBinary go (\f a -> rebuilt (NeutralExpr (UncurriedApp f a))) fn args (goArr go)
  Let ident bLvl v b ->
    descendBind cfg (\v' b' -> rebuilt (NeutralExpr (Let ident bLvl v' b'))) bLvl v b
  EffectBind ident bLvl v b | cfg.crossEffectBind ->
    descendBind cfg (\v' b' -> rebuilt (NeutralExpr (EffectBind ident bLvl v' b'))) bLvl v b
  EffectPure e | cfg.crossEffectBind ->
    mapUnique (rebuilt <<< NeutralExpr <<< EffectPure) (go e)
  Typed ty e -> mapUnique (rebuilt <<< NeutralExpr <<< Typed ty) (go e)
  Syn.TypeApp e ty -> mapUnique (\e' -> rebuilt (NeutralExpr (Syn.TypeApp e' ty))) (go e)
  Accessor e acc | cfg.crossPureOps ->
    mapUnique (\e' -> rebuilt (NeutralExpr (Accessor e' acc))) (go e)
  PrimOp (Op1 op1 e) | cfg.crossPureOps ->
    mapUnique (rebuilt <<< NeutralExpr <<< PrimOp <<< Op1 op1) (go e)
  PrimOp (Op2 op2 e1 e2) | cfg.crossPureOps ->
    goBinary go (\a b -> rebuilt (NeutralExpr (PrimOp (Op2 op2 a b)))) e1 e2 go
  CtorSaturated qual ct tyName tag fields ->
    goCtorFields go fields (\fs -> rebuilt (NeutralExpr (CtorSaturated qual ct tyName tag fs)))
  Branch pairs def -> case go def of
    Replaced d' -> Replaced (rebuilt (NeutralExpr (Branch pairs d')))
    Blocked -> Blocked
    NotFound -> goPairs go pairs (\ps -> rebuilt (NeutralExpr (Branch ps def)))
  Abs params b | cfg.crossAbs ->
    descendAbs cfg (anyBindsLevelNea cfg.target params) (anyInLevelSetNea cfg.repFvs params)
      (\b' -> rebuilt (NeutralExpr (Abs params b')))
      b
  UncurriedAbs params b | cfg.crossAbs ->
    descendAbs cfg (anyBindsLevel cfg.target params) (anyInLevelSet cfg.repFvs params)
      (\b' -> rebuilt (NeutralExpr (UncurriedAbs params b')))
      b
  LetRec l binds b | cfg.crossAbs ->
    descendLetRec cfg l binds b (\bs' b' -> rebuilt (NeutralExpr (LetRec l bs' b')))
  other ->
    if anyNonShadowed cfg.target (hasFreeLevel cfg.target) other then Blocked else NotFound
  where
  go = descendUnique cfg
  rebuilt = cfg.onRebuilt

mapUnique :: forall a b. (a -> b) -> UniqueStep a -> UniqueStep b
mapUnique f = case _ of
  Replaced x -> Replaced (f x)
  Blocked -> Blocked
  NotFound -> NotFound

descendAbs
  :: UniqueConfig
  -> Boolean
  -> Boolean
  -> (NeutralExpr -> NeutralExpr)
  -> NeutralExpr
  -> UniqueResult
descendAbs cfg bindsTarget shadowsFv rebuild b
  | bindsTarget = NotFound
  | shadowsFv = if hasFreeLevel cfg.target b then Blocked else NotFound
  | otherwise = mapUnique rebuild (descendUnique cfg b)

descendLetRec
  :: UniqueConfig
  -> Level
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> (NEA.NonEmptyArray (Tuple Ident NeutralExpr) -> NeutralExpr -> NeutralExpr)
  -> UniqueResult
descendLetRec cfg l binds b rebuild
  | l == cfg.target = NotFound
  | Set.member l cfg.repFvs =
      if NEA.any (\(Tuple _ v) -> hasFreeLevel cfg.target v) binds || hasFreeLevel cfg.target b then
        Blocked
      else NotFound
  | otherwise = case descendUnique cfg b of
      Replaced b' -> Replaced (rebuild binds b')
      Blocked -> Blocked
      NotFound -> case goTupleArr (descendUnique cfg) (NEA.toArray binds) of
        Replaced bs' -> case NEA.fromArray bs' of
          Just ne -> Replaced (rebuild ne b)
          Nothing -> Blocked
        Blocked -> Blocked
        NotFound -> NotFound

goTupleArr
  :: forall k
   . (NeutralExpr -> UniqueResult)
  -> Array (Tuple k NeutralExpr)
  -> UniqueStep (Array (Tuple k NeutralExpr))
goTupleArr go fields = loop 0
  where
  loop i = case A.index fields i of
    Nothing -> NotFound
    Just (Tuple k el) -> case go el of
      Replaced el' -> maybe Blocked Replaced (A.updateAt i (Tuple k el') fields)
      Blocked -> Blocked
      NotFound -> loop (i + 1)

descendBind
  :: UniqueConfig
  -> (NeutralExpr -> NeutralExpr -> NeutralExpr)
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> UniqueResult
descendBind cfg rebuild bLvl v b = case descendUnique cfg v of
  Replaced v' -> Replaced (rebuild v' b)
  Blocked -> Blocked
  NotFound ->
    if bLvl == cfg.target then NotFound
    else if Set.member bLvl cfg.repFvs then
      if hasFreeLevel cfg.target b then Blocked else NotFound
    else mapUnique (rebuild v) (descendUnique cfg b)

goBinary
  :: forall b
   . (NeutralExpr -> UniqueResult)
  -> (NeutralExpr -> b -> NeutralExpr)
  -> NeutralExpr
  -> b
  -> (b -> UniqueStep b)
  -> UniqueResult
goBinary goLeft rebuild left right goRight = case goLeft left of
  Replaced l' -> Replaced (rebuild l' right)
  Blocked -> Blocked
  NotFound -> mapUnique (rebuild left) (goRight right)

goArr :: (NeutralExpr -> UniqueResult) -> Array NeutralExpr -> UniqueStep (Array NeutralExpr)
goArr go arr = loop 0
  where
  loop i = case A.index arr i of
    Nothing -> NotFound
    Just el -> case go el of
      Replaced el' -> maybe Blocked Replaced (A.updateAt i el' arr)
      Blocked -> Blocked
      NotFound -> loop (i + 1)

goNea
  :: (NeutralExpr -> UniqueResult)
  -> NEA.NonEmptyArray NeutralExpr
  -> UniqueStep (NEA.NonEmptyArray NeutralExpr)
goNea go nea = case goArr go (NEA.toArray nea) of
  Replaced arr' -> maybe Blocked Replaced (NEA.fromArray arr')
  Blocked -> Blocked
  NotFound -> NotFound

goCtorFields
  :: (NeutralExpr -> UniqueResult)
  -> Array (Tuple String NeutralExpr)
  -> (Array (Tuple String NeutralExpr) -> NeutralExpr)
  -> UniqueResult
goCtorFields go fields rebuild = mapUnique rebuild (goTupleArr go fields)

goPairs
  :: (NeutralExpr -> UniqueResult)
  -> NEA.NonEmptyArray (Pair NeutralExpr)
  -> (NEA.NonEmptyArray (Pair NeutralExpr) -> NeutralExpr)
  -> UniqueResult
goPairs go pairs rebuild = loop 0 (NEA.toArray pairs)
  where
  updatePair i p arr = case A.updateAt i p arr >>= NEA.fromArray of
    Just nePs -> Replaced (rebuild nePs)
    Nothing -> Blocked
  loop i arr = case A.index arr i of
    Nothing -> NotFound
    Just (Pair c b) -> case go c of
      Replaced c' -> updatePair i (Pair c' b) arr
      Blocked -> Blocked
      NotFound -> case go b of
        Replaced b' -> updatePair i (Pair c b') arr
        Blocked -> Blocked
        NotFound -> loop (i + 1) arr

-- | Traverse immediate non-shadowed children with a change flag, running
-- | `stepAncestor` only when at least one child changed and returning `orig`
-- | untouched otherwise.
traverseChangedNonShadowed
  :: forall m
   . Monad m
  => Level
  -> (NeutralExpr -> NeutralExpr)
  -> (NeutralExpr -> m (Tuple Boolean NeutralExpr))
  -> NeutralExpr
  -> BackendSyntax NeutralExpr
  -> m (Tuple Boolean NeutralExpr)
traverseChangedNonShadowed target stepAncestor go orig = case _ of
  Let ident l v b -> do
    Tuple cv v' <- go v
    Tuple cb b' <- if l == target then pure (Tuple false b) else go b
    pure (finish (cv || cb) (NeutralExpr (Let ident l v' b')))
  EffectBind ident l v b -> do
    Tuple cv v' <- go v
    Tuple cb b' <- if l == target then pure (Tuple false b) else go b
    pure (finish (cv || cb) (NeutralExpr (EffectBind ident l v' b')))
  Abs params b ->
    if anyBindsLevelNea target params then pure (Tuple false orig)
    else do
      Tuple cb b' <- go b
      pure (finish cb (NeutralExpr (Abs params b')))
  UncurriedAbs params b ->
    if anyBindsLevel target params then pure (Tuple false orig)
    else do
      Tuple cb b' <- go b
      pure (finish cb (NeutralExpr (UncurriedAbs params b')))
  UncurriedEffectAbs params b ->
    if anyBindsLevel target params then pure (Tuple false orig)
    else do
      Tuple cb b' <- go b
      pure (finish cb (NeutralExpr (UncurriedEffectAbs params b')))
  LetRec l binds b ->
    if l == target then pure (Tuple false orig)
    else do
      bindsRes <- traverse (\(Tuple id v) -> map (Tuple id) <$> go v) binds
      Tuple cb b' <- go b
      let changed = cb || NEA.any (\(Tuple c _) -> c) bindsRes
      pure (finish changed (NeutralExpr (LetRec l (map (\(Tuple _ p) -> p) bindsRes) b')))
  other -> do
    res <- traverse go other
    if any (\(Tuple c _) -> c) res then
      pure (Tuple true (stepAncestor (NeutralExpr (map (\(Tuple _ e) -> e) res))))
    else pure (Tuple false orig)
  where
  finish changed rebuilt = if changed then Tuple true (stepAncestor rebuilt) else Tuple false orig
