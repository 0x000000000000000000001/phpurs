-- | Escape analysis for local `Data.Array.ST` unboxing into plain PHP arrays.
module Phpurs.CodeGen.Intrinsics.STArrayEscape
  ( onlyUnboxedSTArrayUses
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Effects (isEffectNode)
import Phpurs.CodeGen.Expr.Support (totalUsagesOf)
import Phpurs.CodeGen.TcoHelpers (flattenAnyCall, isMaybeJust, isMaybeNothing, peelType)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

-- | True iff every use of `target` in `body` is strictly as the target `STArray`
-- | argument of a lowered `Data.Array.ST` op in the same PHP function scope
-- | (including inline Effect/ST loops), with zero closure captures or escapes.
onlyUnboxedSTArrayUses :: Maybe Ident -> Level -> TcoExpr -> Boolean
onlyUnboxedSTArrayUses targetIdent target = go true
  where
  go inEff expr@(TcoExpr _ syntax)
    | not inEff && isEffectNode expr = unusedIn expr
    | otherwise = case syntax of
        Typed _ inner -> go inEff inner
        TypeApp inner _ -> go inEff inner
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
matchSafeSTUse target fn args = case peelType fn of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident name))) -> case name, args of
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
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST.Partial")) (Ident name))) ->
    case name, args of
      "peekImpl", [ i, xs ] | isTarget xs -> Just [ i ]
      "pokeImpl", [ i, v, xs ] | isTarget xs -> Just [ i, v ]
      _, _ -> Nothing
  _ -> Nothing
  where
  isTarget e = case peelType e of
    TcoExpr _ (Local _ l) -> l == target
    _ -> false

checkInlineLoop :: Level -> (Boolean -> TcoExpr -> Boolean) -> TcoExpr -> Maybe Boolean
checkInlineLoop target go expr = case flattenAnyCall expr of
  Tuple head args -> case peelType head, args of
    TcoExpr _ (Var (Qualified (Just (ModuleName m)) (Ident name))), [ lo, hi, fn ]
      | (m == "Effect" && name == "forE") || (m == "Control.Monad.ST.Internal" && name == "for") ->
          case matchSingleAbs fn of
            Just { paramLvl, body } ->
              Just
                (go false lo && go false hi && (paramLvl == target || go true (unwrapDefer body)))
            Nothing -> Nothing
    TcoExpr _ (Var (Qualified (Just (ModuleName m)) (Ident name))), [ xs, fn ]
      | (m == "Effect" && name == "foreachE")
          || (m == "Control.Monad.ST.Internal" && name == "foreach") ->
          case matchSingleAbs fn of
            Just { paramLvl, body } ->
              Just (go false xs && (paramLvl == target || go true (unwrapDefer body)))
            Nothing -> Nothing
    TcoExpr _ (Var (Qualified (Just (ModuleName m)) (Ident name))), [ c, b ]
      | (m == "Effect" && name == "whileE")
          || (m == "Control.Monad.ST.Internal" && name == "while")
      , isInlineEff c && isInlineEff b ->
          Just (go true (unwrapDefer c) && go true (unwrapDefer b))
    TcoExpr _ (Var (Qualified (Just (ModuleName "Effect")) (Ident "untilE"))), [ b ]
      | isInlineEff b -> Just (go true (unwrapDefer b))
    _, _ -> Nothing
  where
  matchSingleAbs e = case peelType e of
    TcoExpr _ (Abs params b) -> case NEA.toArray params of
      [ Tuple _ paramLvl ] -> Just { paramLvl, body: b }
      _ -> Nothing
    _ -> Nothing
  isInlineEff e = case peelType e of
    TcoExpr _ (EffectDefer _) -> true
    _ -> isEffectNode e
  unwrapDefer e = case peelType e of
    TcoExpr _ (EffectDefer inner) -> inner
    _ -> e
