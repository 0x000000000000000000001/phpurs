-- | Shared lexical scope queries, capture-avoiding traversals, substitutions,
-- | and local-availability descents across TAST passes.
module Phpurs.TastPass.Common.Scope
  ( module ReExports
  , allNonShadowed
  , allNonShadowedTracking
  , anyNonShadowed
  , anyNonShadowedTracking
  , bindsLevel
  , countLevel
  , descendLocals
  , foldNonShadowed
  , freeLevels
  , hasFreeLevel
  , mapNonShadowed
  , maxBinderLevel
  , maxLevel
  , renameLevel
  , renameLevelWithIdent
  , replaceLevelWithExpr
  , traverseNonShadowed
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder)
import Phpurs.TastPass.Common.ScopeWalk
  ( anyBindsLevel
  , countLevelCap
  ) as ReExports
import Phpurs.TastPass.Common.ScopeWalk
  ( anyBindsLevel
  , anyBindsLevelNea
  , anyInLevelSet
  , anyInLevelSetNea
  , countLevelCap
  , syntaxAll
  , syntaxAny
  )
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

maxBinderLevel :: Array Binder -> Int
maxBinderLevel = foldl (\m (Tuple _ l) -> max m (unwrap l)) 0

-- | Highest lexical `Level` referenced or bound anywhere in an expression.
maxLevel :: NeutralExpr -> Int
maxLevel (NeutralExpr syntax) = case syntax of
  Local _ l -> unwrap l
  Let _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  EffectBind _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  Abs params body -> max (maxBinderLevel (NEA.toArray params)) (maxLevel body)
  UncurriedAbs params body -> max (maxBinderLevel params) (maxLevel body)
  UncurriedEffectAbs params body -> max (maxBinderLevel params) (maxLevel body)
  LetRec l binds body ->
    max (unwrap l)
      (max (foldl (\m (Tuple _ v) -> max m (maxLevel v)) 0 (NEA.toArray binds)) (maxLevel body))
  other -> foldl (\m child -> max m (maxLevel child)) 0 other

-- | Fold over immediate children of `syntax` that are not shadowed by a
-- | rebinding of `target`.
foldNonShadowed
  :: forall a
   . Level
  -> (a -> NeutralExpr -> a)
  -> a
  -> BackendSyntax NeutralExpr
  -> a
foldNonShadowed target step init = case _ of
  Let _ l val body ->
    let
      acc1 = step init val
    in
      if l == target then acc1 else step acc1 body
  EffectBind _ l val body ->
    let
      acc1 = step init val
    in
      if l == target then acc1 else step acc1 body
  Abs params body ->
    if anyBindsLevelNea target params then init else step init body
  UncurriedAbs params body ->
    if anyBindsLevel target params then init else step init body
  UncurriedEffectAbs params body ->
    if anyBindsLevel target params then init else step init body
  LetRec l binds body ->
    if l == target then init
    else step (foldl (\acc (Tuple _ v) -> step acc v) init binds) body
  other -> foldl step init other

-- | Short-circuiting universal check over all non-shadowed children.
allNonShadowed :: Level -> (NeutralExpr -> Boolean) -> BackendSyntax NeutralExpr -> Boolean
allNonShadowed target check = case _ of
  Let _ l val body -> check val && (l == target || check body)
  EffectBind _ l val body -> check val && (l == target || check body)
  Abs params body -> anyBindsLevelNea target params || check body
  UncurriedAbs params body -> anyBindsLevel target params || check body
  UncurriedEffectAbs params body -> anyBindsLevel target params || check body
  LetRec l binds body ->
    l == target || (NEA.all (\(Tuple _ v) -> check v) binds && check body)
  other -> syntaxAll check other

-- | Short-circuiting existential check over all non-shadowed children.
anyNonShadowed :: Level -> (NeutralExpr -> Boolean) -> BackendSyntax NeutralExpr -> Boolean
anyNonShadowed target check = case _ of
  Let _ l val body -> check val || (l /= target && check body)
  EffectBind _ l val body -> check val || (l /= target && check body)
  Abs params body -> not (anyBindsLevelNea target params) && check body
  UncurriedAbs params body -> not (anyBindsLevel target params) && check body
  UncurriedEffectAbs params body -> not (anyBindsLevel target params) && check body
  LetRec l binds body ->
    l /= target && (NEA.any (\(Tuple _ v) -> check v) binds || check body)
  other -> syntaxAny check other

-- | Universal check over non-shadowed children while tracking whether any level
-- | in `tracked` has been shadowed by an enclosing binder.
allNonShadowedTracking
  :: Level
  -> Set Level
  -> Boolean
  -> (Boolean -> NeutralExpr -> Boolean)
  -> BackendSyntax NeutralExpr
  -> Boolean
allNonShadowedTracking target tracked shadowed check = case _ of
  Let _ l val body ->
    check shadowed val && (l == target || check (shadowed || Set.member l tracked) body)
  EffectBind _ l val body ->
    check shadowed val && (l == target || check (shadowed || Set.member l tracked) body)
  Abs params body ->
    anyBindsLevelNea target params || check (shadowed || anyInLevelSetNea tracked params) body
  UncurriedAbs params body ->
    anyBindsLevel target params || check (shadowed || anyInLevelSet tracked params) body
  UncurriedEffectAbs params body ->
    anyBindsLevel target params || check (shadowed || anyInLevelSet tracked params) body
  LetRec l binds body ->
    if l == target then true
    else
      let
        sh' = shadowed || Set.member l tracked
      in
        NEA.all (\(Tuple _ v) -> check sh' v) binds && check sh' body
  other -> syntaxAll (check shadowed) other

-- | Existential dual of `allNonShadowedTracking`.
anyNonShadowedTracking
  :: Level
  -> Set Level
  -> Boolean
  -> (Boolean -> NeutralExpr -> Boolean)
  -> BackendSyntax NeutralExpr
  -> Boolean
anyNonShadowedTracking target tracked shadowed check = case _ of
  Let _ l val body ->
    check shadowed val || (l /= target && check (shadowed || Set.member l tracked) body)
  EffectBind _ l val body ->
    check shadowed val || (l /= target && check (shadowed || Set.member l tracked) body)
  Abs params body ->
    not (anyBindsLevelNea target params) && check (shadowed || anyInLevelSetNea tracked params) body
  UncurriedAbs params body ->
    not (anyBindsLevel target params) && check (shadowed || anyInLevelSet tracked params) body
  UncurriedEffectAbs params body ->
    not (anyBindsLevel target params) && check (shadowed || anyInLevelSet tracked params) body
  LetRec l binds body ->
    if l == target then false
    else
      let
        sh' = shadowed || Set.member l tracked
      in
        NEA.any (\(Tuple _ v) -> check sh' v) binds || check sh' body
  other -> syntaxAny (check shadowed) other

-- | Count free occurrences of `target` in an expression.
countLevel :: Level -> NeutralExpr -> Int
countLevel = countLevelCap top

-- | Short-circuiting check for any free occurrence of `target`.
hasFreeLevel :: Level -> NeutralExpr -> Boolean
hasFreeLevel target expr = countLevelCap 1 target expr > 0

-- | Whether `target` is bound anywhere inside an expression.
bindsLevel :: Level -> NeutralExpr -> Boolean
bindsLevel target (NeutralExpr syntax) = case syntax of
  Let _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  EffectBind _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  Abs params body -> anyBindsLevelNea target params || bindsLevel target body
  UncurriedAbs params body -> anyBindsLevel target params || bindsLevel target body
  UncurriedEffectAbs params body -> anyBindsLevel target params || bindsLevel target body
  LetRec l binds body ->
    l == target
      || NEA.any (\(Tuple _ v) -> bindsLevel target v) binds
      || bindsLevel target body
  other -> syntaxAny (bindsLevel target) other

-- | Set of lexical levels occurring free in an expression.
freeLevels :: NeutralExpr -> Set Level
freeLevels = go Set.empty
  where
  addParams bound = foldl (\s (Tuple _ l) -> Set.insert l s) bound
  go bound (NeutralExpr syntax) = case syntax of
    Local _ l -> if Set.member l bound then Set.empty else Set.singleton l
    Let _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
    EffectBind _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
    Abs params body -> go (addParams bound (NEA.toArray params)) body
    UncurriedAbs params body -> go (addParams bound params) body
    UncurriedEffectAbs params body -> go (addParams bound params) body
    LetRec l binds body ->
      let
        bound' = Set.insert l bound
      in
        Set.union
          (foldl (\s (Tuple _ v) -> Set.union s (go bound' v)) Set.empty (NEA.toArray binds))
          (go bound' body)
    other -> foldl (\s child -> Set.union s (go bound child)) Set.empty other

-- | Rewrite all immediate non-shadowed children of `syntax`.
mapNonShadowed
  :: Level -> (NeutralExpr -> NeutralExpr) -> BackendSyntax NeutralExpr -> NeutralExpr
mapNonShadowed target go = case _ of
  Let ident l val body ->
    NeutralExpr (Let ident l (go val) (if l == target then body else go body))
  EffectBind ident l val body ->
    NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
  Abs params body ->
    NeutralExpr (Abs params (if anyBindsLevel target (NEA.toArray params) then body else go body))
  UncurriedAbs params body ->
    NeutralExpr (UncurriedAbs params (if anyBindsLevel target params then body else go body))
  UncurriedEffectAbs params body ->
    NeutralExpr (UncurriedEffectAbs params (if anyBindsLevel target params then body else go body))
  LetRec l binds body ->
    if l == target then NeutralExpr (LetRec l binds body)
    else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
  other -> NeutralExpr (map go other)

-- | Applicative traversal over immediate non-shadowed children of `syntax`.
traverseNonShadowed
  :: forall m
   . Applicative m
  => Level
  -> (NeutralExpr -> m NeutralExpr)
  -> BackendSyntax NeutralExpr
  -> m NeutralExpr
traverseNonShadowed target go = case _ of
  Let ident l v b ->
    (\v' b' -> NeutralExpr (Let ident l v' b'))
      <$> go v
      <*> (if l == target then pure b else go b)
  EffectBind ident l v b ->
    (\v' b' -> NeutralExpr (EffectBind ident l v' b'))
      <$> go v
      <*> (if l == target then pure b else go b)
  Abs params b ->
    if anyBindsLevel target (NEA.toArray params) then pure (NeutralExpr (Abs params b))
    else (\b' -> NeutralExpr (Abs params b')) <$> go b
  UncurriedAbs params b ->
    if anyBindsLevel target params then pure (NeutralExpr (UncurriedAbs params b))
    else (\b' -> NeutralExpr (UncurriedAbs params b')) <$> go b
  UncurriedEffectAbs params b ->
    if anyBindsLevel target params then pure (NeutralExpr (UncurriedEffectAbs params b))
    else (\b' -> NeutralExpr (UncurriedEffectAbs params b')) <$> go b
  LetRec l binds b ->
    if l == target then pure (NeutralExpr (LetRec l binds b))
    else
      (\binds' b' -> NeutralExpr (LetRec l binds' b'))
        <$> traverse (\(Tuple id v) -> Tuple id <$> go v) binds
        <*> go b
  other -> NeutralExpr <$> traverse go other

-- | Substitute every free reference to `target` with `replacement`.
replaceLevelWithExpr :: Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
replaceLevelWithExpr target replacement = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == target -> replacement
    other -> mapNonShadowed target go other

-- | Rename every free reference to `oldLvl` to `newLvl`, preserving its `Maybe Ident`.
renameLevel :: Level -> Level -> NeutralExpr -> NeutralExpr
renameLevel oldLvl newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local id l -> NeutralExpr (Local id (if l == oldLvl then newLvl else l))
    other -> mapNonShadowed oldLvl go other

-- | Rename every free reference to `old` to `Local newId newLvl`.
renameLevelWithIdent :: Level -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr
renameLevelWithIdent old newId newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == old -> NeutralExpr (Local newId newLvl)
    other -> mapNonShadowed old go other

-- | Descend one syntax layer while updating the set of already-evaluated
-- | lexical `Binder`s in scope. `LetRec` deletes its recursive binders from
-- | `available` so recursive/uninitialized captures are excluded.
descendLocals
  :: forall m
   . Applicative m
  => (Set Binder -> NeutralExpr -> m NeutralExpr)
  -> Set Binder
  -> BackendSyntax NeutralExpr
  -> m NeutralExpr
descendLocals recur available syntax = NeutralExpr <$> case syntax of
  Abs args body -> Abs args <$> recur (Set.union available (Set.fromFoldable args)) body
  UncurriedAbs args body ->
    UncurriedAbs args <$> recur (Set.union available (Set.fromFoldable args)) body
  UncurriedEffectAbs args body ->
    UncurriedEffectAbs args <$> recur (Set.union available (Set.fromFoldable args)) body
  Let ident l value body ->
    Let ident l <$> recur available value <*> recur (Set.insert (Tuple ident l) available) body
  EffectBind ident l value body ->
    EffectBind ident l
      <$> recur available value
      <*> recur (Set.insert (Tuple ident l) available) body
  LetRec l bindings body ->
    let
      outside =
        foldl (\s (Tuple ident _) -> Set.delete (Tuple (Just ident) l) s) available bindings
    in
      LetRec l <$> traverse (traverse (recur outside)) bindings <*> recur outside body
  _ -> traverse (recur available) syntax
