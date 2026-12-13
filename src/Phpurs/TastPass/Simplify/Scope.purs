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
  , BackendOperator2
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
replaceUniqueOccurrence cfg root = case go root of
  Replaced e -> Just e
  _ -> Nothing
  where
  target = cfg.target
  repFvs = cfg.repFvs
  crossEffectBind = cfg.crossEffectBind
  crossPureOps = cfg.crossPureOps
  crossAbs = cfg.crossAbs
  onApp = cfg.onApp
  onUncurriedApp = cfg.onUncurriedApp
  rebuilt = cfg.onRebuilt
  hasFreeTarget = hasFreeLevel target

  go expr@(NeutralExpr syntax) = case syntax of
    Local _ l -> if l == target then Blocked else NotFound
    App fn args -> case onApp go expr fn args of
      Just res -> res
      Nothing -> descendApp go rebuilt fn args
    UncurriedApp fn args -> case onUncurriedApp fn args of
      Just res -> res
      Nothing -> descendUncurriedApp go rebuilt fn args
    Let ident bLvl v b ->
      descendUniqueBind go target repFvs rebuilt (Let ident bLvl) bLvl v b
    EffectBind ident bLvl v b | crossEffectBind ->
      descendUniqueBind go target repFvs rebuilt (EffectBind ident bLvl) bLvl v b
    EffectPure e | crossEffectBind -> wrapUnique rebuilt EffectPure (go e)
    Typed ty e -> wrapUnique rebuilt (Typed ty) (go e)
    Syn.TypeApp e ty -> wrapUnique rebuilt (\e' -> Syn.TypeApp e' ty) (go e)
    Accessor e acc | crossPureOps -> wrapUnique rebuilt (\e' -> Accessor e' acc) (go e)
    PrimOp (Op1 op1 e) | crossPureOps -> wrapUnique rebuilt (PrimOp <<< Op1 op1) (go e)
    PrimOp (Op2 op2 e1 e2) | crossPureOps -> descendOp2 go rebuilt op2 e1 e2
    CtorSaturated qual ct tyName tag fields ->
      wrapUnique rebuilt (CtorSaturated qual ct tyName tag) (goCtorFields go fields)
    Branch pairs def -> descendBranch go rebuilt pairs def
    Abs params b | crossAbs ->
      descendAbsSingle go target repFvs rebuilt (anyBindsLevelNea target params)
        (anyInLevelSetNea repFvs params)
        (Abs params)
        b
    UncurriedAbs params b | crossAbs ->
      descendAbsSingle go target repFvs rebuilt (anyBindsLevel target params)
        (anyInLevelSet repFvs params)
        (UncurriedAbs params)
        b
    LetRec l binds b | crossAbs -> descendLetRecSingle go target repFvs rebuilt l binds b
    other -> if anyNonShadowed target hasFreeTarget other then Blocked else NotFound

type GoUnique = NeutralExpr -> UniqueResult
type Rebuilt = NeutralExpr -> NeutralExpr

wrapUnique
  :: forall a. Rebuilt -> (a -> BackendSyntax NeutralExpr) -> UniqueStep a -> UniqueResult
wrapUnique rebuilt ctor = case _ of
  Replaced e' -> Replaced (rebuilt (NeutralExpr (ctor e')))
  Blocked -> Blocked
  NotFound -> NotFound

descendApp :: GoUnique -> Rebuilt -> NeutralExpr -> NEA.NonEmptyArray NeutralExpr -> UniqueResult
descendApp go rebuilt fn args = case go fn of
  Replaced fn' -> Replaced (rebuilt (NeutralExpr (App fn' args)))
  Blocked -> Blocked
  NotFound -> case goArr go (NEA.toArray args) of
    Replaced arr' -> maybe Blocked (Replaced <<< rebuilt <<< NeutralExpr <<< App fn)
      (NEA.fromArray arr')
    Blocked -> Blocked
    NotFound -> NotFound

descendUncurriedApp :: GoUnique -> Rebuilt -> NeutralExpr -> Array NeutralExpr -> UniqueResult
descendUncurriedApp go rebuilt fn args = case go fn of
  Replaced fn' -> Replaced (rebuilt (NeutralExpr (UncurriedApp fn' args)))
  Blocked -> Blocked
  NotFound -> wrapUnique rebuilt (UncurriedApp fn) (goArr go args)

descendUniqueBind
  :: GoUnique
  -> Level
  -> Set Level
  -> Rebuilt
  -> (NeutralExpr -> NeutralExpr -> BackendSyntax NeutralExpr)
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> UniqueResult
descendUniqueBind go target repFvs rebuilt ctor bLvl v b = case go v of
  Replaced v' -> Replaced (rebuilt (NeutralExpr (ctor v' b)))
  Blocked -> Blocked
  NotFound ->
    if bLvl == target then NotFound
    else if Set.member bLvl repFvs then
      if hasFreeLevel target b then Blocked else NotFound
    else wrapUnique rebuilt (ctor v) (go b)

descendOp2 :: GoUnique -> Rebuilt -> BackendOperator2 -> NeutralExpr -> NeutralExpr -> UniqueResult
descendOp2 go rebuilt op2 e1 e2 = case go e1 of
  Replaced e1' -> Replaced (rebuilt (NeutralExpr (PrimOp (Op2 op2 e1' e2))))
  Blocked -> Blocked
  NotFound -> wrapUnique rebuilt (\e2' -> PrimOp (Op2 op2 e1 e2')) (go e2)

descendBranch
  :: GoUnique -> Rebuilt -> NEA.NonEmptyArray (Pair NeutralExpr) -> NeutralExpr -> UniqueResult
descendBranch go rebuilt pairs def = case go def of
  Replaced d' -> Replaced (rebuilt (NeutralExpr (Branch pairs d')))
  Blocked -> Blocked
  NotFound -> wrapUnique rebuilt (\ps -> Branch ps def) (goPairs go pairs)

descendAbsSingle
  :: GoUnique
  -> Level
  -> Set Level
  -> Rebuilt
  -> Boolean
  -> Boolean
  -> (NeutralExpr -> BackendSyntax NeutralExpr)
  -> NeutralExpr
  -> UniqueResult
descendAbsSingle go target _ rebuilt bindsTarget shadowsFv ctor b
  | bindsTarget = NotFound
  | shadowsFv = if hasFreeLevel target b then Blocked else NotFound
  | otherwise = wrapUnique rebuilt ctor (go b)

descendLetRecSingle
  :: GoUnique
  -> Level
  -> Set Level
  -> Rebuilt
  -> Level
  -> NEA.NonEmptyArray (Tuple Ident NeutralExpr)
  -> NeutralExpr
  -> UniqueResult
descendLetRecSingle go target repFvs rebuilt l binds b
  | l == target = NotFound
  | Set.member l repFvs =
      if anyLetRecFree target binds || hasFreeLevel target b then Blocked else NotFound
  | otherwise = case go b of
      Replaced b' -> Replaced (rebuilt (NeutralExpr (LetRec l binds b')))
      Blocked -> Blocked
      NotFound -> case goLetRecBinds go (NEA.toArray binds) of
        Replaced bs' -> maybe Blocked
          (Replaced <<< rebuilt <<< NeutralExpr <<< \ne -> LetRec l ne b)
          (NEA.fromArray bs')
        Blocked -> Blocked
        NotFound -> NotFound

goArr :: GoUnique -> Array NeutralExpr -> UniqueStep (Array NeutralExpr)
goArr go arr = loop 0
  where
  loop i = case A.index arr i of
    Nothing -> NotFound
    Just el -> case go el of
      Replaced el' -> maybe Blocked Replaced (A.updateAt i el' arr)
      Blocked -> Blocked
      NotFound -> loop (i + 1)

goCtorFields
  :: GoUnique -> Array (Tuple String NeutralExpr) -> UniqueStep (Array (Tuple String NeutralExpr))
goCtorFields go fields = loop 0
  where
  loop i = case A.index fields i of
    Nothing -> NotFound
    Just (Tuple k el) -> case go el of
      Replaced el' -> maybe Blocked Replaced (A.updateAt i (Tuple k el') fields)
      Blocked -> Blocked
      NotFound -> loop (i + 1)

goLetRecBinds
  :: GoUnique -> Array (Tuple Ident NeutralExpr) -> UniqueStep (Array (Tuple Ident NeutralExpr))
goLetRecBinds go binds = loop 0
  where
  loop i = case A.index binds i of
    Nothing -> NotFound
    Just (Tuple k el) -> case go el of
      Replaced el' -> maybe Blocked Replaced (A.updateAt i (Tuple k el') binds)
      Blocked -> Blocked
      NotFound -> loop (i + 1)

anyLetRecFree :: Level -> NEA.NonEmptyArray (Tuple Ident NeutralExpr) -> Boolean
anyLetRecFree target binds = loop 0 (NEA.toArray binds)
  where
  loop i arr = case A.index arr i of
    Nothing -> false
    Just (Tuple _ v) -> hasFreeLevel target v || loop (i + 1) arr

goPairs
  :: GoUnique
  -> NEA.NonEmptyArray (Pair NeutralExpr)
  -> UniqueStep (NEA.NonEmptyArray (Pair NeutralExpr))
goPairs go pairs = loop 0 (NEA.toArray pairs)
  where
  updatePair i p arr = case A.updateAt i p arr >>= NEA.fromArray of
    Just nePs -> Replaced nePs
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
