-- | Direct, zero-closure, short-circuiting traversals over `BackendSyntax` for
-- | `Phpurs.TastPass.Common.Scope` and bounded AST size queries.
module Phpurs.TastPass.Common.ScopeWalk
  ( anyBindsLevel
  , anyBindsLevelNea
  , anyInLevelSet
  , anyInLevelSetNea
  , countLevelCap
  , exprSizeCap
  , syntaxAll
  , syntaxAny
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder)
import PureScript.Backend.Optimizer.CoreFn (Literal(..), Prop(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendEffect(..)
  , BackendOperator(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

anyBindsLevel :: Level -> Array Binder -> Boolean
anyBindsLevel target bs = loop 0
  where
  loop i = case A.index bs i of
    Nothing -> false
    Just (Tuple _ l) -> l == target || loop (i + 1)

anyBindsLevelNea :: Level -> NEA.NonEmptyArray Binder -> Boolean
anyBindsLevelNea target = anyBindsLevel target <<< NEA.toArray

anyInLevelSet :: Set Level -> Array Binder -> Boolean
anyInLevelSet levels bs = loop 0
  where
  loop i = case A.index bs i of
    Nothing -> false
    Just (Tuple _ l) -> Set.member l levels || loop (i + 1)

anyInLevelSetNea :: Set Level -> NEA.NonEmptyArray Binder -> Boolean
anyInLevelSetNea levels = anyInLevelSet levels <<< NEA.toArray

-- | Count free occurrences of `target` in an expression, stopping early as soon
-- | as `cap` occurrences have been found.
countLevelCap :: Int -> Level -> NeutralExpr -> Int
countLevelCap cap target = countLevelGo cap target 0

countLevelGo :: Int -> Level -> Int -> NeutralExpr -> Int
countLevelGo cap target acc (NeutralExpr syntax)
  | acc >= cap = acc
  | otherwise = case syntax of
      Local _ l -> if l == target then acc + 1 else acc
      Var _ -> acc
      CtorDef _ _ _ _ -> acc
      PrimUndefined -> acc
      Fail _ -> acc
      Lit lit -> countLevelLit cap target acc lit
      App f xs -> countLevelNea cap target (countLevelGo cap target acc f) xs
      TypeApp e _ -> countLevelGo cap target acc e
      Typed _ e -> countLevelGo cap target acc e
      Abs ps b -> if anyBindsLevelNea target ps then acc else countLevelGo cap target acc b
      UncurriedAbs ps b -> if anyBindsLevel target ps then acc else countLevelGo cap target acc b
      UncurriedEffectAbs ps b ->
        if anyBindsLevel target ps then acc else countLevelGo cap target acc b
      UncurriedApp f xs -> countLevelArr cap target (countLevelGo cap target acc f) xs
      UncurriedEffectApp f xs -> countLevelArr cap target (countLevelGo cap target acc f) xs
      Accessor e _ -> countLevelGo cap target acc e
      Update e ps -> countLevelProps cap target (countLevelGo cap target acc e) ps
      CtorSaturated _ _ _ _ fs -> countLevelTupleArr cap target acc fs
      LetRec l bs b ->
        if l == target then acc
        else countLevelGo cap target (countLevelTupleNea cap target acc bs) b
      Let _ l v b -> countLevelBind cap target acc l v b
      EffectBind _ l v b -> countLevelBind cap target acc l v b
      EffectPure e -> countLevelGo cap target acc e
      EffectDefer e -> countLevelGo cap target acc e
      Branch ps d -> countLevelGo cap target (countLevelPairs cap target acc ps) d
      PrimOp op -> countLevelOp cap target acc op
      PrimEffect eff -> countLevelEff cap target acc eff

countLevelBind :: Int -> Level -> Int -> Level -> NeutralExpr -> NeutralExpr -> Int
countLevelBind cap target acc l v b =
  let
    acc1 = countLevelGo cap target acc v
  in
    if l == target || acc1 >= cap then acc1 else countLevelGo cap target acc1 b

countLevelLit :: Int -> Level -> Int -> Literal NeutralExpr -> Int
countLevelLit cap target acc = case _ of
  LitArray xs -> countLevelArr cap target acc xs
  LitRecord ps -> countLevelProps cap target acc ps
  _ -> acc

countLevelOp :: Int -> Level -> Int -> BackendOperator NeutralExpr -> Int
countLevelOp cap target acc = case _ of
  Op1 _ a -> countLevelGo cap target acc a
  Op2 _ a b -> countLevelGo cap target (countLevelGo cap target acc a) b

countLevelEff :: Int -> Level -> Int -> BackendEffect NeutralExpr -> Int
countLevelEff cap target acc = case _ of
  EffectRefNew a -> countLevelGo cap target acc a
  EffectRefRead a -> countLevelGo cap target acc a
  EffectRefWrite a b -> countLevelGo cap target (countLevelGo cap target acc a) b

countLevelArr :: Int -> Level -> Int -> Array NeutralExpr -> Int
countLevelArr cap target acc0 xs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case A.index xs i of
        Nothing -> acc
        Just x -> loop (i + 1) (countLevelGo cap target acc x)

countLevelNea :: Int -> Level -> Int -> NEA.NonEmptyArray NeutralExpr -> Int
countLevelNea cap target acc0 xs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case NEA.index xs i of
        Nothing -> acc
        Just x -> loop (i + 1) (countLevelGo cap target acc x)

countLevelProps :: Int -> Level -> Int -> Array (Prop NeutralExpr) -> Int
countLevelProps cap target acc0 ps = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case A.index ps i of
        Nothing -> acc
        Just (Prop _ v) -> loop (i + 1) (countLevelGo cap target acc v)

countLevelTupleArr :: forall a. Int -> Level -> Int -> Array (Tuple a NeutralExpr) -> Int
countLevelTupleArr cap target acc0 fs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case A.index fs i of
        Nothing -> acc
        Just (Tuple _ v) -> loop (i + 1) (countLevelGo cap target acc v)

countLevelTupleNea
  :: forall a. Int -> Level -> Int -> NEA.NonEmptyArray (Tuple a NeutralExpr) -> Int
countLevelTupleNea cap target acc0 bs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case NEA.index bs i of
        Nothing -> acc
        Just (Tuple _ v) -> loop (i + 1) (countLevelGo cap target acc v)

countLevelPairs :: Int -> Level -> Int -> NEA.NonEmptyArray (Pair NeutralExpr) -> Int
countLevelPairs cap target acc0 ps = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case NEA.index ps i of
        Nothing -> acc
        Just (Pair c b) ->
          loop (i + 1) (countLevelGo cap target (countLevelGo cap target acc c) b)

-- | Count AST nodes in `expr` (peeling `Typed` and `TypeApp` wrappers to match
-- | `Simplify.Support.exprSize`), stopping early once `cap` is reached.
exprSizeCap :: Int -> NeutralExpr -> Int
exprSizeCap cap = exprSizeGo cap 0

exprSizeGo :: Int -> Int -> NeutralExpr -> Int
exprSizeGo cap acc (NeutralExpr syntax)
  | acc >= cap = acc
  | otherwise = case syntax of
      Typed _ e -> exprSizeGo cap acc e
      TypeApp e _ -> exprSizeGo cap acc e
      Var _ -> acc + 1
      Local _ _ -> acc + 1
      CtorDef _ _ _ _ -> acc + 1
      PrimUndefined -> acc + 1
      Fail _ -> acc + 1
      Lit lit -> exprSizeLit cap (acc + 1) lit
      App f xs -> exprSizeNea cap (exprSizeGo cap (acc + 1) f) xs
      Abs _ b -> exprSizeGo cap (acc + 1) b
      UncurriedAbs _ b -> exprSizeGo cap (acc + 1) b
      UncurriedEffectAbs _ b -> exprSizeGo cap (acc + 1) b
      UncurriedApp f xs -> exprSizeArr cap (exprSizeGo cap (acc + 1) f) xs
      UncurriedEffectApp f xs -> exprSizeArr cap (exprSizeGo cap (acc + 1) f) xs
      Accessor e _ -> exprSizeGo cap (acc + 1) e
      Update e ps -> exprSizeProps cap (exprSizeGo cap (acc + 1) e) ps
      CtorSaturated _ _ _ _ fs -> exprSizeTupleArr cap (acc + 1) fs
      LetRec _ bs b -> exprSizeGo cap (exprSizeTupleNea cap (acc + 1) bs) b
      Let _ _ v b -> exprSizeGo cap (exprSizeGo cap (acc + 1) v) b
      EffectBind _ _ v b -> exprSizeGo cap (exprSizeGo cap (acc + 1) v) b
      EffectPure e -> exprSizeGo cap (acc + 1) e
      EffectDefer e -> exprSizeGo cap (acc + 1) e
      Branch ps d -> exprSizeGo cap (exprSizePairs cap (acc + 1) ps) d
      PrimOp op -> case op of
        Op1 _ a -> exprSizeGo cap (acc + 1) a
        Op2 _ a b -> exprSizeGo cap (exprSizeGo cap (acc + 1) a) b
      PrimEffect eff -> case eff of
        EffectRefNew a -> exprSizeGo cap (acc + 1) a
        EffectRefRead a -> exprSizeGo cap (acc + 1) a
        EffectRefWrite a b -> exprSizeGo cap (exprSizeGo cap (acc + 1) a) b

exprSizeLit :: Int -> Int -> Literal NeutralExpr -> Int
exprSizeLit cap acc = case _ of
  LitArray xs -> exprSizeArr cap acc xs
  LitRecord ps -> exprSizeProps cap acc ps
  _ -> acc

exprSizeArr :: Int -> Int -> Array NeutralExpr -> Int
exprSizeArr cap acc0 xs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case A.index xs i of
        Nothing -> acc
        Just x -> loop (i + 1) (exprSizeGo cap acc x)

exprSizeNea :: Int -> Int -> NEA.NonEmptyArray NeutralExpr -> Int
exprSizeNea cap acc0 xs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case NEA.index xs i of
        Nothing -> acc
        Just x -> loop (i + 1) (exprSizeGo cap acc x)

exprSizeProps :: Int -> Int -> Array (Prop NeutralExpr) -> Int
exprSizeProps cap acc0 ps = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case A.index ps i of
        Nothing -> acc
        Just (Prop _ v) -> loop (i + 1) (exprSizeGo cap acc v)

exprSizeTupleArr :: forall a. Int -> Int -> Array (Tuple a NeutralExpr) -> Int
exprSizeTupleArr cap acc0 fs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case A.index fs i of
        Nothing -> acc
        Just (Tuple _ v) -> loop (i + 1) (exprSizeGo cap acc v)

exprSizeTupleNea :: forall a. Int -> Int -> NEA.NonEmptyArray (Tuple a NeutralExpr) -> Int
exprSizeTupleNea cap acc0 bs = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case NEA.index bs i of
        Nothing -> acc
        Just (Tuple _ v) -> loop (i + 1) (exprSizeGo cap acc v)

exprSizePairs :: Int -> Int -> NEA.NonEmptyArray (Pair NeutralExpr) -> Int
exprSizePairs cap acc0 ps = loop 0 acc0
  where
  loop i acc
    | acc >= cap = acc
    | otherwise = case NEA.index ps i of
        Nothing -> acc
        Just (Pair c b) -> loop (i + 1) (exprSizeGo cap (exprSizeGo cap acc c) b)

-- | Short-circuiting universal predicate over immediate child expressions.
syntaxAll :: (NeutralExpr -> Boolean) -> BackendSyntax NeutralExpr -> Boolean
syntaxAll p = case _ of
  Var _ -> true
  Local _ _ -> true
  CtorDef _ _ _ _ -> true
  PrimUndefined -> true
  Fail _ -> true
  Lit lit -> case lit of
    LitArray xs -> A.all p xs
    LitRecord ps -> A.all (\(Prop _ v) -> p v) ps
    _ -> true
  App f xs -> p f && NEA.all p xs
  TypeApp e _ -> p e
  Typed _ e -> p e
  Abs _ b -> p b
  UncurriedAbs _ b -> p b
  UncurriedEffectAbs _ b -> p b
  UncurriedApp f xs -> p f && A.all p xs
  UncurriedEffectApp f xs -> p f && A.all p xs
  Accessor e _ -> p e
  Update e ps -> p e && A.all (\(Prop _ v) -> p v) ps
  CtorSaturated _ _ _ _ fs -> A.all (\(Tuple _ v) -> p v) fs
  LetRec _ bs b -> NEA.all (\(Tuple _ v) -> p v) bs && p b
  Let _ _ v b -> p v && p b
  EffectBind _ _ v b -> p v && p b
  EffectPure e -> p e
  EffectDefer e -> p e
  Branch ps d -> NEA.all (\(Pair c b) -> p c && p b) ps && p d
  PrimOp op -> case op of
    Op1 _ a -> p a
    Op2 _ a b -> p a && p b
  PrimEffect eff -> case eff of
    EffectRefNew a -> p a
    EffectRefRead a -> p a
    EffectRefWrite a b -> p a && p b

-- | Short-circuiting existential predicate over immediate child expressions.
syntaxAny :: (NeutralExpr -> Boolean) -> BackendSyntax NeutralExpr -> Boolean
syntaxAny p = case _ of
  Var _ -> false
  Local _ _ -> false
  CtorDef _ _ _ _ -> false
  PrimUndefined -> false
  Fail _ -> false
  Lit lit -> case lit of
    LitArray xs -> A.any p xs
    LitRecord ps -> A.any (\(Prop _ v) -> p v) ps
    _ -> false
  App f xs -> p f || NEA.any p xs
  TypeApp e _ -> p e
  Typed _ e -> p e
  Abs _ b -> p b
  UncurriedAbs _ b -> p b
  UncurriedEffectAbs _ b -> p b
  UncurriedApp f xs -> p f || A.any p xs
  UncurriedEffectApp f xs -> p f || A.any p xs
  Accessor e _ -> p e
  Update e ps -> p e || A.any (\(Prop _ v) -> p v) ps
  CtorSaturated _ _ _ _ fs -> A.any (\(Tuple _ v) -> p v) fs
  LetRec _ bs b -> NEA.any (\(Tuple _ v) -> p v) bs || p b
  Let _ _ v b -> p v || p b
  EffectBind _ _ v b -> p v || p b
  EffectPure e -> p e
  EffectDefer e -> p e
  Branch ps d -> NEA.any (\(Pair c b) -> p c || p b) ps || p d
  PrimOp op -> case op of
    Op1 _ a -> p a
    Op2 _ a b -> p a || p b
  PrimEffect eff -> case eff of
    EffectRefNew a -> p a
    EffectRefRead a -> p a
    EffectRefWrite a b -> p a || p b
