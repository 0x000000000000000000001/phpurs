-- | PHP signatures and runtime arity derived from typed optimizer expressions.
module Phpurs.CodeGen.Types
  ( FunctionType
  , exprTypeToPhpType
  , extractFuncType
  , getRetType
  , nonCallableMarker
  , remainingArity
  , zipArgsWithTypes
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Maybe (Maybe(..), fromMaybe)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (ExprType(..))
import PureScript.Backend.Optimizer.Syntax as Syn

type FunctionType = { fArgs :: Array ExprType, fRet :: ExprType }

extractFuncType :: TcoExpr -> Maybe FunctionType
extractFuncType (TcoExpr _ (Syn.Typed ty inner)) = case ty of
  Func args ret -> Just (flattenFuncType args ret)
  _ -> extractFuncType inner
  where
  flattenFuncType args (Func moreArgs ret) = flattenFuncType (args <> moreArgs) ret
  flattenFuncType args ret = { fArgs: args, fRet: ret }
extractFuncType _ = Nothing

zipArgsWithTypes :: Array String -> Maybe FunctionType -> Array { name :: String, type_ :: String }
zipArgsWithTypes names = case _ of
  Just { fArgs } -> Array.mapWithIndex
    (\index name -> { name, type_: exprTypeToPhpType (fromMaybe Any (Array.index fArgs index)) })
    names
  Nothing -> map (\name -> { name, type_: "" }) names

-- | Internal return-type marker indicating that `ExprType` proves the return
-- | value is never a PureScript function/callable, while omitting a PHP return
-- | type declaration at the signature boundary.
nonCallableMarker :: String
nonCallableMarker = "!noncallable"

getRetType :: Int -> Maybe FunctionType -> String
getRetType arity = case _ of
  Just { fArgs, fRet } ->
    if arity /= Array.length fArgs then ""
    else case exprTypeToPhpType fRet of
      "" | isProvenNonCallableType fRet -> nonCallableMarker
      ty -> ty
  Nothing -> ""

isProvenNonCallableType :: ExprType -> Boolean
isProvenNonCallableType = case _ of
  Int -> true
  Number -> true
  String -> true
  Char -> true
  Boolean -> true
  Unit -> true
  Array _ -> true
  Record _ -> true
  ADT name _ _ -> isKnownDataAdt name
  _ -> false

-- | Core standard-library `data` types (never `newtype`s, so never erased to a
-- | callable closure at runtime).
isKnownDataAdt :: String -> Boolean
isKnownDataAdt = case _ of
  "Data.Maybe.Maybe" -> true
  "Data.Either.Either" -> true
  "Data.Tuple.Tuple" -> true
  "Data.Ordering.Ordering" -> true
  "Data.List.Types.List" -> true
  "Data.NonEmpty.NonEmpty" -> true
  "Data.Map.Internal.Map" -> true
  "Data.Map.Internal.Split" -> true
  "Data.Map.Internal.SplitLast" -> true
  "Data.CatList.CatList" -> true
  "Data.CatQueue.CatQueue" -> true
  _ -> false

-- | Only scalar types currently become PHP signature checks. An empty string
-- | omits the PHP type declaration at this boundary.
exprTypeToPhpType :: ExprType -> String
exprTypeToPhpType = case _ of
  Int -> "int"
  Number -> "float"
  String -> "string"
  Boolean -> "bool"
  _ -> ""

-- | A partial application can retain the callee's pre-application annotation,
-- | including an already applied dictionary. Both forwarding wrappers and the
-- | printer's arity table must describe the remaining runtime arguments.
remainingArity :: TcoExpr -> Int
remainingArity expr = max 0 (annotatedArity expr - appliedArgs expr)

annotatedArity :: TcoExpr -> Int
annotatedArity (TcoExpr _ syntax) = case syntax of
  Syn.Typed (Func args _) _ -> Array.length args
  Syn.Typed _ inner -> annotatedArity inner
  _ -> 0

appliedArgs :: TcoExpr -> Int
appliedArgs (TcoExpr _ syntax) = case syntax of
  Syn.Typed _ inner -> appliedArgs inner
  Syn.App fn args -> Array.length (toArray args) + appliedArgs fn
  Syn.UncurriedApp _ args -> Array.length args
  Syn.TypeApp inner _ -> appliedArgs inner
  _ -> 0
