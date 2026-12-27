-- | Shared AST matchers, iterable-normalization helpers, list-node builders,
-- | and tuple escape analysis for `Array` and `List` loop lowering.
module Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( appendConsNode
  , consClass
  , isNonListIterableCond
  , isOrderingTriple
  , isToCharCodeVar
  , isTopLevelVar
  , isTupleCtor
  , matchCall1
  , matchCall2
  , matchCall3
  , nilInstance
  , normalizeIterableStmt
  , onlyTupleFields
  , split2
  , split3
  , split4
  , split5
  , split6
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Loops.Common (countTcoLevel, flattenAnyCall, isCtor0, isLocalTco, peelTco)
import Phpurs.CodeGen.TcoHelpers (qualifyCtorName)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level)
import PureScript.Backend.Optimizer.Syntax as Syn

consClass :: String
consClass = qualifyCtorName "Data.List.Types" "Cons"

nilClass :: String
nilClass = qualifyCtorName "Data.List.Types" "Nil"

nilInstance :: PhpExpr
nilInstance = PhpRaw (nilClass <> "::$instance")

-- | Append a new `Cons(valExpr, Nil)` node onto mutable sentinel cursor
-- | `$tailVar` in O(1) without intermediate reversal.
appendConsNode :: String -> String -> PhpExpr -> Array PhpExpr
appendConsNode nodeVar tailVar valExpr =
  [ PhpAssign nodeVar (PhpNew consClass [ valExpr, nilInstance ])
  , PhpAssignExpr (PhpPropertyAccess (PhpVar tailVar) "value1") (PhpVar nodeVar)
  , PhpAssign tailVar (PhpVar nodeVar)
  ]

-- | Guard condition matching PHP values that are not dense 0-indexed list arrays
-- | (e.g. associative/sparse PHP arrays or `Traversable` iterators).
isNonListIterableCond :: String -> PhpExpr
isNonListIterableCond srcVar =
  PhpRaw ("!(\\is_array($" <> srcVar <> ") && \\array_is_list($" <> srcVar <> "))")

-- | Normalize arbitrary PHP iterables or sparse/associative arrays into dense
-- | 0-indexed PHP lists before indexed `while ($i < $len)` traversal. Used by
-- | FFI-backed entry points whose runtime implementations accept generic PHP
-- | iterables (`arrayMap`, `filterImpl`, `mapMaybe`, `anyImpl`, `allImpl`,
-- | `arrayBind`, `nub`, and fused `arrayMap`/`filterImpl`/`mapWithIndex` folds).
-- | Pure array ops guaranteed to receive dense PureScript lists (or that branch
-- | to the runtime fallback via `isNonListIterableCond`) omit this guard.
normalizeIterableStmt :: String -> PhpExpr
normalizeIterableStmt srcVar =
  PhpIf (isNonListIterableCond srcVar)
    [ PhpAssign srcVar
        ( PhpRaw
            ( "\\is_array($" <> srcVar <> ") ? \\array_values($" <> srcVar
                <> ") : \\iterator_to_array($"
                <> srcVar
                <> ", false)"
            )
        )
    ]
    []

split2 :: Array TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr, extra :: Array TcoExpr }
split2 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: extra } -> Just { a, b, extra }
    Nothing -> Nothing
  Nothing -> Nothing

split3
  :: Array TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr, c :: TcoExpr, extra :: Array TcoExpr }
split3 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case split2 t1 of
    Just { a: b, b: c, extra } -> Just { a, b, c, extra }
    Nothing -> Nothing
  Nothing -> Nothing

split4
  :: Array TcoExpr
  -> Maybe { a :: TcoExpr, b :: TcoExpr, c :: TcoExpr, d :: TcoExpr, extra :: Array TcoExpr }
split4 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case split3 t1 of
    Just { a: b, b: c, c: d, extra } -> Just { a, b, c, d, extra }
    Nothing -> Nothing
  Nothing -> Nothing

split5
  :: Array TcoExpr
  -> Maybe
       { a :: TcoExpr
       , b :: TcoExpr
       , c :: TcoExpr
       , d :: TcoExpr
       , e :: TcoExpr
       , extra :: Array TcoExpr
       }
split5 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case split4 t1 of
    Just { a: b, b: c, c: d, d: e, extra } -> Just { a, b, c, d, e, extra }
    Nothing -> Nothing
  Nothing -> Nothing

split6
  :: Array TcoExpr
  -> Maybe
       { a :: TcoExpr
       , b :: TcoExpr
       , c :: TcoExpr
       , d :: TcoExpr
       , e :: TcoExpr
       , f :: TcoExpr
       , extra :: Array TcoExpr
       }
split6 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case split5 t1 of
    Just { a: b, b: c, c: d, d: e, e: f, extra } -> Just { a, b, c, d, e, f, extra }
    Nothing -> Nothing
  Nothing -> Nothing

matchCall1 :: String -> String -> TcoExpr -> Maybe TcoExpr
matchCall1 modName fnName expr = case flattenAnyCall expr of
  Tuple head [ a ] -> case peelTco head of
    Var (Qualified (Just (ModuleName m)) (Ident n)) | m == modName && n == fnName -> Just a
    _ -> Nothing
  _ -> Nothing

matchCall2 :: String -> String -> TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr }
matchCall2 modName fnName expr = case flattenAnyCall expr of
  Tuple head [ a, b ] -> case peelTco head of
    Var (Qualified (Just (ModuleName m)) (Ident n)) | m == modName && n == fnName ->
      Just { a, b }
    _ -> Nothing
  _ -> Nothing

matchCall3 :: String -> String -> TcoExpr -> Maybe { a :: TcoExpr, b :: TcoExpr, c :: TcoExpr }
matchCall3 modName fnName expr = case flattenAnyCall expr of
  Tuple head [ a, b, c ] -> case peelTco head of
    Var (Qualified (Just (ModuleName m)) (Ident n)) | m == modName && n == fnName ->
      Just { a, b, c }
    _ -> Nothing
  _ -> Nothing

isTupleCtor :: TcoExpr -> Boolean
isTupleCtor expr = case peelTco expr of
  Var (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")) -> true
  _ -> false

isToCharCodeVar :: TcoExpr -> Boolean
isToCharCodeVar expr = case peelTco expr of
  Var (Qualified (Just (ModuleName m)) (Ident "toCharCode")) ->
    m == "Data.Enum" || m == "Data.Char"
  _ -> false

isTopLevelVar :: TcoExpr -> Boolean
isTopLevelVar expr = case peelTco expr of
  Var (Qualified (Just _) _) -> true
  _ -> false

-- | Match the standard `(LT, EQ, GT)` ordering constructor triple passed to
-- | `Data.Ord.ord*Impl` primitives.
isOrderingTriple :: TcoExpr -> TcoExpr -> TcoExpr -> Boolean
isOrderingTriple lt eq gt =
  isCtor0 "Data.Ordering" "LT" lt
    && isCtor0 "Data.Ordering" "EQ" eq
    && isCtor0 "Data.Ordering" "GT" gt

-- | Verify that local `target` is only ever accessed via `Tuple`'s `value0`
-- | or `value1` fields and never escapes into closures, effect thunks, or
-- | arbitrary expressions, enabling zero-allocation tuple scalarization.
onlyTupleFields :: Level -> TcoExpr -> Boolean
onlyTupleFields target expr@(TcoExpr _ syntax) = case syntax of
  Typed _ inner -> onlyTupleFields target inner
  Syn.TypeApp inner _ -> onlyTupleFields target inner
  Accessor base
    (GetCtorField (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")) _ _ _ prop _)
    | isLocalTco target base && (prop == "value0" || prop == "value1") ->
        true
  Local _ l | l == target ->
    false
  Let _ l val body ->
    onlyTupleFields target val && (l == target || onlyTupleFields target body)
  EffectBind _ l val body ->
    onlyTupleFields target val && (l == target || onlyTupleFields target body)
  Abs _ _ ->
    countTcoLevel target expr == 0
  UncurriedAbs _ _ ->
    countTcoLevel target expr == 0
  UncurriedEffectAbs _ _ ->
    countTcoLevel target expr == 0
  EffectDefer _ ->
    countTcoLevel target expr == 0
  LetRec _ _ _ ->
    countTcoLevel target expr == 0
  other ->
    foldl (\acc child -> acc && onlyTupleFields target child) true other
