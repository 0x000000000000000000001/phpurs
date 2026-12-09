-- | Escape and usage analyses for `Data.Array.ST` unboxing and `EffectBind`
-- | `Maybe` deforestation.
module Phpurs.CodeGen.Intrinsics.STArrayEscape
  ( isMaybeJust
  , isMaybeNothing
  , onlyUnboxedSTArrayUses
  , onlyUsesMaybeTagAndVal
  , peelT
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Effects (isEffectNode)
import Phpurs.CodeGen.Expr.Support (flattenApp, totalUsagesOf)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

-- | True iff every use of `target` in `body` is strictly as the target `STArray`
-- | argument of a lowered `Data.Array.ST` op in the same PHP function scope
-- | (including inline Effect/ST loops), with zero closure captures or escapes.
onlyUnboxedSTArrayUses :: Maybe Ident -> Level -> TcoExpr -> Boolean
onlyUnboxedSTArrayUses targetIdent target = go true
  where
  go inEff expr@(TcoExpr _ syntax) = case syntax of
    Typed _ inner -> go inEff inner
    Syn.TypeApp inner _ -> go inEff inner
    Local _ l -> l /= target
    Let _ l v b -> go false v && (l == target || go inEff b)
    EffectBind _ l v b -> go true v && (l == target || go true b)
    Branch pairs def ->
      all (\(Pair c b) -> go false c && go inEff b) (NEA.toArray pairs) && go inEff def
    UncurriedEffectApp fn args
      | Just otherArgs <- matchSafeSTUse target fn args -> all (go false) otherArgs
    App _ _ | inEff, Just ok <- checkInlineLoop target go expr -> ok
    UncurriedApp _ _ | inEff, Just ok <- checkInlineLoop target go expr -> ok
    Abs params b ->
      Array.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || unusedIn b
    UncurriedAbs params b ->
      Array.any (\(Tuple _ l) -> l == target) params || unusedIn b
    UncurriedEffectAbs params b ->
      Array.any (\(Tuple _ l) -> l == target) params || unusedIn b
    EffectDefer b -> unusedIn b
    LetRec l binds b ->
      l == target || (all (\(Tuple _ v) -> unusedIn v) (NEA.toArray binds) && go inEff b)
    other -> foldl (\acc child -> acc && go false child) true other

  unusedIn e = totalUsagesOf (TcoLocal targetIdent target) (tcoAnalysisOf e) == 0

matchSafeSTUse :: Level -> TcoExpr -> Array TcoExpr -> Maybe (Array TcoExpr)
matchSafeSTUse target fn args = case peelT fn, args of
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident name)), _ -> case name, args of
    "pushImpl", [ v, xs ] | isTarget xs -> Just [ v ]
    "pushAllImpl", [ as, xs ] | isTarget xs -> Just [ as ]
    "popImpl", [ j, n, xs ] | isMaybeJust j && isMaybeNothing n && isTarget xs -> Just []
    "shiftImpl", [ j, n, xs ] | isMaybeJust j && isMaybeNothing n && isTarget xs -> Just []
    "peekImpl", [ j, n, i, xs ] | isMaybeJust j && isMaybeNothing n && isTarget xs -> Just [ i ]
    "pokeImpl", [ i, v, xs ] | isTarget xs -> Just [ i, v ]
    "lengthImpl", [ xs ] | isTarget xs -> Just []
    "unsafeFreezeImpl", [ xs ] | isTarget xs -> Just []
    "freezeImpl", [ xs ] | isTarget xs -> Just []
    "cloneImpl", [ xs ] | isTarget xs -> Just []
    "unshiftAllImpl", [ as, xs ] | isTarget xs -> Just [ as ]
    "spliceImpl", [ i, n, bs, xs ] | isTarget xs -> Just [ i, n, bs ]
    _, _ -> Nothing
  _, _ -> Nothing
  where
  isTarget e = case peelT e of
    Local _ l -> l == target
    _ -> false

checkInlineLoop :: Level -> (Boolean -> TcoExpr -> Boolean) -> TcoExpr -> Maybe Boolean
checkInlineLoop target go expr = case flattenApp expr of
  Tuple head args -> case peelT head, args of
    Var (Qualified (Just (ModuleName m)) (Ident name)), [ lo, hi, fn ]
      | (m == "Effect" && name == "forE") || (m == "Control.Monad.ST.Internal" && name == "for") ->
          case matchSingleAbs fn of
            Just { paramLvl, body } ->
              Just
                (go false lo && go false hi && (paramLvl == target || go true (unwrapDefer body)))
            Nothing -> Nothing
    Var (Qualified (Just (ModuleName m)) (Ident name)), [ xs, fn ]
      | (m == "Effect" && name == "foreachE")
          || (m == "Control.Monad.ST.Internal" && name == "foreach") ->
          case matchSingleAbs fn of
            Just { paramLvl, body } ->
              Just (go false xs && (paramLvl == target || go true (unwrapDefer body)))
            Nothing -> Nothing
    Var (Qualified (Just (ModuleName m)) (Ident name)), [ c, b ]
      | (m == "Effect" && name == "whileE")
          || (m == "Control.Monad.ST.Internal" && name == "while")
      , isInlineEff c && isInlineEff b ->
          Just (go true (unwrapDefer c) && go true (unwrapDefer b))
    Var (Qualified (Just (ModuleName "Effect")) (Ident "untilE")), [ b ]
      | isInlineEff b -> Just (go true (unwrapDefer b))
    _, _ -> Nothing
  where
  matchSingleAbs e = case peelT e of
    Abs params b -> case NEA.toArray params of
      [ Tuple _ paramLvl ] -> Just { paramLvl, body: b }
      _ -> Nothing
    _ -> Nothing
  isInlineEff e = case peelT e of
    EffectDefer _ -> true
    _ -> isEffectNode e
  unwrapDefer e = case peelT e of
    EffectDefer inner -> inner
    _ -> e

-- | True iff `target` is only scrutinized via `OpIsTag Data.Maybe.{Just,Nothing}`
-- | and `.value0`, without escaping or being captured by any closure or `EffectDefer`.
onlyUsesMaybeTagAndVal :: Maybe Ident -> Level -> TcoExpr -> Boolean
onlyUsesMaybeTagAndVal targetIdent target = go
  where
  go (TcoExpr _ syntax) = case syntax of
    PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Maybe")) (Ident tag))) subj)
      | (tag == "Just" || tag == "Nothing")
      , Local _ l <- peelT subj
      , l == target -> true
    Accessor subj (GetCtorField _ _ _ _ "value0" 0)
      | Local _ l <- peelT subj
      , l == target -> true
    Local _ l -> l /= target
    Let _ l v b -> go v && (l == target || go b)
    EffectBind _ l v b -> go v && (l == target || go b)
    Abs params b ->
      Array.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || unusedIn b
    UncurriedAbs params b ->
      Array.any (\(Tuple _ l) -> l == target) params || unusedIn b
    UncurriedEffectAbs params b ->
      Array.any (\(Tuple _ l) -> l == target) params || unusedIn b
    EffectDefer b -> unusedIn b
    LetRec l binds b ->
      l == target || (all (\(Tuple _ v) -> unusedIn v) (NEA.toArray binds) && go b)
    other -> foldl (\acc child -> acc && go child) true other

  unusedIn e = totalUsagesOf (TcoLocal targetIdent target) (tcoAnalysisOf e) == 0

peelT :: TcoExpr -> BackendSyntax TcoExpr
peelT (TcoExpr _ s) = case s of
  Typed _ inner -> peelT inner
  Syn.TypeApp inner _ -> peelT inner
  other -> other

isMaybeJust :: TcoExpr -> Boolean
isMaybeJust e = case peelT e of
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) -> true
  _ -> false

isMaybeNothing :: TcoExpr -> Boolean
isMaybeNothing e = case peelT e of
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
  _ -> false
