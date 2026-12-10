-- | Shared inspection and construction of the optimizer's typed expressions.
-- | These helpers do not establish a pass-specific purity or ownership proof.
module Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , LetFrame
  , bounded
  , collectFlatApps
  , distinct
  , distinctBinderLevels
  , extractLetFrames
  , hasType
  , int
  , integer
  , isLocalBinder
  , isQualVar
  , local
  , peel
  , peelOuterTyped
  , qualified
  , require
  , rewrapLetFrames
  , rewrapOuterTyped
  , scalarInput
  , signature
  , typed
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldr)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import PureScript.Backend.Optimizer.CoreFn
  ( ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendEffect(..)
  , BackendOperator(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

type Binder = Tuple (Maybe Ident) Level

type LetFrame = { ident :: Maybe Ident, level :: Level, value :: NeutralExpr }

-- | `Maybe`-based proof guard used by passes that cannot fail softly.
require :: Boolean -> Maybe Unit
require true = Just unit
require false = Nothing

-- | Check `NeutralExpr` size, depth and immediate width before a pass walks
-- | recursively. The PHP-AST counterpart is local to its pass.
bounded :: Int -> NeutralExpr -> Boolean
bounded cap expr = boundedGo cap 0 0 expr >= 0

boundedGo :: Int -> Int -> Int -> NeutralExpr -> Int
boundedGo cap depth count (NeutralExpr syntax)
  | count < 0 || count >= cap || depth > Budget.boundedDepth = -1
  | otherwise =
      let
        c1 = count + 1
        d1 = depth + 1
      in
        case syntax of
          Var _ -> c1
          Local _ _ -> c1
          CtorDef _ _ _ _ -> c1
          PrimUndefined -> c1
          Fail _ -> c1
          Lit lit -> boundedLit cap d1 c1 lit
          App f xs ->
            if 1 + NEA.length xs > Budget.boundedWidth then -1
            else boundedNea cap d1 (boundedGo cap d1 c1 f) xs
          Syn.TypeApp e _ -> boundedGo cap d1 c1 e
          Typed _ e -> boundedGo cap d1 c1 e
          Abs _ b -> boundedGo cap d1 c1 b
          UncurriedAbs _ b -> boundedGo cap d1 c1 b
          UncurriedEffectAbs _ b -> boundedGo cap d1 c1 b
          UncurriedApp f xs ->
            if 1 + A.length xs > Budget.boundedWidth then -1
            else boundedArr cap d1 (boundedGo cap d1 c1 f) xs
          UncurriedEffectApp f xs ->
            if 1 + A.length xs > Budget.boundedWidth then -1
            else boundedArr cap d1 (boundedGo cap d1 c1 f) xs
          Accessor e _ -> boundedGo cap d1 c1 e
          Update e ps ->
            if 1 + A.length ps > Budget.boundedWidth then -1
            else boundedProps cap d1 (boundedGo cap d1 c1 e) ps
          CtorSaturated _ _ _ _ fs ->
            if A.length fs > Budget.boundedWidth then -1
            else boundedTupleArr cap d1 c1 fs
          LetRec _ bs b ->
            if NEA.length bs + 1 > Budget.boundedWidth then -1
            else boundedGo cap d1 (boundedTupleNea cap d1 c1 bs) b
          Let _ _ v b -> boundedGo cap d1 (boundedGo cap d1 c1 v) b
          EffectBind _ _ v b -> boundedGo cap d1 (boundedGo cap d1 c1 v) b
          EffectPure e -> boundedGo cap d1 c1 e
          EffectDefer e -> boundedGo cap d1 c1 e
          Branch ps d ->
            if NEA.length ps * 2 + 1 > Budget.boundedWidth then -1
            else boundedGo cap d1 (boundedPairs cap d1 c1 ps) d
          PrimOp op -> case op of
            Op1 _ a -> boundedGo cap d1 c1 a
            Op2 _ a b -> boundedGo cap d1 (boundedGo cap d1 c1 a) b
          PrimEffect eff -> case eff of
            EffectRefNew a -> boundedGo cap d1 c1 a
            EffectRefRead a -> boundedGo cap d1 c1 a
            EffectRefWrite a b -> boundedGo cap d1 (boundedGo cap d1 c1 a) b

boundedLit :: Int -> Int -> Int -> Literal NeutralExpr -> Int
boundedLit cap d c = case _ of
  LitArray xs ->
    if A.length xs > Budget.boundedWidth then -1 else boundedArr cap d c xs
  LitRecord ps ->
    if A.length ps > Budget.boundedWidth then -1 else boundedProps cap d c ps
  _ -> c

boundedArr :: Int -> Int -> Int -> Array NeutralExpr -> Int
boundedArr cap d c0 xs = loop 0 c0
  where
  loop i c
    | c < 0 = -1
    | otherwise = case A.index xs i of
        Nothing -> c
        Just x -> loop (i + 1) (boundedGo cap d c x)

boundedNea :: Int -> Int -> Int -> NEA.NonEmptyArray NeutralExpr -> Int
boundedNea cap d c0 xs = loop 0 c0
  where
  loop i c
    | c < 0 = -1
    | otherwise = case NEA.index xs i of
        Nothing -> c
        Just x -> loop (i + 1) (boundedGo cap d c x)

boundedProps :: Int -> Int -> Int -> Array (Prop NeutralExpr) -> Int
boundedProps cap d c0 ps = loop 0 c0
  where
  loop i c
    | c < 0 = -1
    | otherwise = case A.index ps i of
        Nothing -> c
        Just (Prop _ v) -> loop (i + 1) (boundedGo cap d c v)

boundedTupleArr :: forall a. Int -> Int -> Int -> Array (Tuple a NeutralExpr) -> Int
boundedTupleArr cap d c0 fs = loop 0 c0
  where
  loop i c
    | c < 0 = -1
    | otherwise = case A.index fs i of
        Nothing -> c
        Just (Tuple _ v) -> loop (i + 1) (boundedGo cap d c v)

boundedTupleNea :: forall a. Int -> Int -> Int -> NEA.NonEmptyArray (Tuple a NeutralExpr) -> Int
boundedTupleNea cap d c0 bs = loop 0 c0
  where
  loop i c
    | c < 0 = -1
    | otherwise = case NEA.index bs i of
        Nothing -> c
        Just (Tuple _ v) -> loop (i + 1) (boundedGo cap d c v)

boundedPairs :: Int -> Int -> Int -> NEA.NonEmptyArray (Pair NeutralExpr) -> Int
boundedPairs cap d c0 ps = loop 0 c0
  where
  loop i c
    | c < 0 = -1
    | otherwise = case NEA.index ps i of
        Nothing -> c
        Just (Pair cond body) -> loop (i + 1) (boundedGo cap d (boundedGo cap d c cond) body)

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ e)) = peel e
peel (NeutralExpr (Syn.TypeApp e _)) = peel e
peel (NeutralExpr syntax) = syntax

peelOuterTyped :: NeutralExpr -> Tuple (Array ExprType) NeutralExpr
peelOuterTyped (NeutralExpr (Typed ty inner)) =
  let
    Tuple tys core = peelOuterTyped inner
  in
    Tuple (A.cons ty tys) core
peelOuterTyped e = Tuple [] e

rewrapOuterTyped :: Array ExprType -> NeutralExpr -> NeutralExpr
rewrapOuterTyped tys e = foldr (\ty acc -> NeutralExpr (Typed ty acc)) e tys

collectFlatApps :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectFlatApps e = case peel e of
  App fn args ->
    let
      Tuple h earlier = collectFlatApps fn
    in
      Tuple h (earlier <> NEA.toArray args)
  _ -> Tuple e []

extractLetFrames :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractLetFrames e = case peel e of
  Let ident level value body ->
    let
      Tuple rest inner = extractLetFrames body
    in
      Tuple (A.cons { ident, level, value } rest) inner
  _ -> Tuple [] e

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

hasType :: ExprType -> NeutralExpr -> Boolean
hasType ty (NeutralExpr (Typed actual _)) = ty == actual
hasType ty (NeutralExpr (Syn.TypeApp e _)) = hasType ty e
hasType _ _ = false

local :: Level -> NeutralExpr -> Boolean
local level expr = case peel expr of
  Local _ actual -> level == actual
  _ -> false

integer :: NeutralExpr -> Maybe Int
integer expr = case peel expr of
  Lit (LitInt n) -> Just n
  _ -> Nothing

typed :: ExprType -> NeutralExpr -> NeutralExpr
typed ty = NeutralExpr <<< Typed ty

int :: Int -> NeutralExpr
int = typed Int <<< NeutralExpr <<< Lit <<< LitInt

-- | Match both components when the proof depends on the exact binder.
isLocalBinder :: Binder -> NeutralExpr -> Boolean
isLocalBinder binder expr = case peel expr of
  Local ident level -> binder == Tuple ident level
  _ -> false

-- | Build a module-qualified identifier.
qualified :: String -> String -> Qualified Ident
qualified mn ident = Qualified (Just (ModuleName mn)) (Ident ident)

-- | Check whether `expr` (after peeling types) is a `Var` referencing `mn.ident`.
isQualVar :: String -> String -> NeutralExpr -> Boolean
isQualVar mn ident expr = case peel expr of
  Var q -> q == qualified mn ident
  _ -> false

-- | Whether all elements of `xs` are pairwise distinct.
distinct :: forall a. Ord a => Array a -> Boolean
distinct xs = Set.size (Set.fromFoldable xs) == A.length xs

-- | Whether all binders carry pairwise distinct lexical levels.
distinctBinderLevels :: Array Binder -> Boolean
distinctBinderLevels bs = distinct (map (\(Tuple _ l) -> l) bs)

-- | Whether `expr` is an `Int`-typed integer literal or an already-evaluated
-- | lexical local present in `available`.
scalarInput :: Set Binder -> NeutralExpr -> Boolean
scalarInput available expr = hasType Int expr && case peel expr of
  Lit (LitInt _) -> true
  Local ident level -> Set.member (Tuple ident level) available
  _ -> false

-- | Find the first function annotation, retaining its argument and result types.
signature :: NeutralExpr -> Maybe { args :: Array ExprType, ret :: ExprType }
signature (NeutralExpr (Typed (Func args ret) _)) = Just { args, ret }
signature (NeutralExpr (Typed _ e)) = signature e
signature (NeutralExpr (Syn.TypeApp e _)) = signature e
signature _ = Nothing
