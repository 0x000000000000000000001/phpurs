-- | Shared AST matchers, PHP statement builders, and tuple escape analysis for
-- | `Array` and `List` loop lowering.
module Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( consClass
  , decStmt
  , incStmt
  , isTopLevelVar
  , isTupleCtor
  , matchCall1
  , matchCall2
  , matchCall3
  , nilClass
  , nilInstance
  , normalizeIterableStmt
  , onlyTupleFields
  , pushStmt
  , split2
  , split3
  , split4
  , split5
  , split6
  , tupleClass
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Loops.Common (countTcoLevel, flattenAnyCall, isLocalTco, peelTco)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level)
import PureScript.Backend.Optimizer.Syntax as Syn

tupleClass :: String
tupleClass = "\\Data\\Tuple\\Data_Tuple_Tuple"

consClass :: String
consClass = "\\Data\\List\\Types\\Data_List_Types_Cons"

nilClass :: String
nilClass = "\\Data\\List\\Types\\Data_List_Types_Nil"

nilInstance :: PhpExpr
nilInstance = PhpRaw (nilClass <> "::$instance")

pushStmt :: String -> PhpExpr -> PhpExpr
pushStmt outVar valExpr = PhpAssignExpr (PhpRaw ("$" <> outVar <> "[]")) valExpr

incStmt :: String -> PhpExpr
incStmt idxVar = PhpAssign idxVar (PhpBinOp "+" (PhpVar idxVar) (PhpInt 1))

decStmt :: String -> PhpExpr
decStmt idxVar = PhpAssign idxVar (PhpBinOp "-" (PhpVar idxVar) (PhpInt 1))

normalizeIterableStmt :: String -> PhpExpr
normalizeIterableStmt srcVar =
  PhpIf (PhpRaw ("!(\\is_array($" <> srcVar <> ") && \\array_is_list($" <> srcVar <> "))"))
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
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: t2 } -> case Array.uncons t2 of
      Just { head: c, tail: extra } -> Just { a, b, c, extra }
      Nothing -> Nothing
    Nothing -> Nothing
  Nothing -> Nothing

split4
  :: Array TcoExpr
  -> Maybe { a :: TcoExpr, b :: TcoExpr, c :: TcoExpr, d :: TcoExpr, extra :: Array TcoExpr }
split4 args = case Array.uncons args of
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: t2 } -> case Array.uncons t2 of
      Just { head: c, tail: t3 } -> case Array.uncons t3 of
        Just { head: d, tail: extra } -> Just { a, b, c, d, extra }
        Nothing -> Nothing
      Nothing -> Nothing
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
  Just { head: a, tail: t1 } -> case Array.uncons t1 of
    Just { head: b, tail: t2 } -> case Array.uncons t2 of
      Just { head: c, tail: t3 } -> case Array.uncons t3 of
        Just { head: d, tail: t4 } -> case Array.uncons t4 of
          Just { head: e, tail: extra } -> Just { a, b, c, d, e, extra }
          Nothing -> Nothing
        Nothing -> Nothing
      Nothing -> Nothing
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

isTopLevelVar :: TcoExpr -> Boolean
isTopLevelVar expr = case peelTco expr of
  Var (Qualified (Just _) _) -> true
  _ -> false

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
