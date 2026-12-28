-- | PHP signatures and runtime arity derived from typed optimizer expressions.
module Phpurs.CodeGen.Types
  ( exprTypeToPhpType
  , extractFuncType
  , getExprRetType
  , getRetType
  , getRetTypeWith
  , isBinaryBytesType
  , isNonNullArrayElem
  , isNonNullSTPeekElem
  , remainingArity
  , zipArgsWithTypes
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpParam, nonCallableMarker)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (ExprType(..))
import PureScript.Backend.Optimizer.Syntax as Syn

type FunctionType = { fArgs :: Array ExprType, fRet :: ExprType }

extractFuncType :: TcoExpr -> Maybe FunctionType
extractFuncType (TcoExpr _ (Syn.Typed ty inner)) = case unwrapForAll ty of
  Func args ret -> Just (flattenFuncType args ret)
  _ -> extractFuncType inner
  where
  unwrapForAll (ForAll _ innerTy) = unwrapForAll innerTy
  unwrapForAll other = other
  flattenFuncType args (Func moreArgs ret) = flattenFuncType (args <> moreArgs) ret
  flattenFuncType args (ForAll _ ret) = flattenFuncType args ret
  flattenFuncType args ret = { fArgs: args, fRet: ret }
extractFuncType _ = Nothing

zipArgsWithTypes :: Array String -> Maybe FunctionType -> Array PhpParam
zipArgsWithTypes names = case _ of
  Just { fArgs } -> Array.mapWithIndex
    (\index name -> { name, type_: exprTypeToPhpType (fromMaybe Any (Array.index fArgs index)) })
    names
  Nothing -> map (\name -> { name, type_: "" }) names

getRetType :: Int -> Maybe FunctionType -> String
getRetType = getRetTypeWith Set.empty

getRetTypeWith :: Set String -> Int -> Maybe FunctionType -> String
getRetTypeWith knownDataAdts arity = case _ of
  Just { fArgs, fRet } ->
    if arity /= Array.length fArgs then ""
    else case exprTypeToPhpType fRet of
      "" | isProvenNonCallableType knownDataAdts fRet -> nonCallableMarker
      ty -> ty
  Nothing -> ""

-- | Return-type annotation derived directly from a body expression's `Typed`
-- | wrapper when an enclosing `Abs` lacks an explicit `Func` type.
getExprRetType :: Set String -> TcoExpr -> String
getExprRetType knownDataAdts (TcoExpr _ syntax) = case syntax of
  Syn.Typed ty inner -> case exprTypeToPhpType ty of
    "" ->
      if isProvenNonCallableType knownDataAdts ty then nonCallableMarker
      else getExprRetType knownDataAdts inner
    phpTy -> phpTy
  _ -> ""

isProvenNonCallableType :: Set String -> ExprType -> Boolean
isProvenNonCallableType knownDataAdts = case _ of
  Int -> true
  Number -> true
  String -> true
  Char -> true
  Boolean -> true
  Unit -> true
  Array _ -> true
  Record _ -> true
  ty | isBinaryBytesType ty -> true
  ADT name _ _ -> isKnownDataAdt name || Set.member name knownDataAdts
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

-- | True when `ExprType` proves a PHP runtime value is never `null`.
isNonNullElemType :: Set String -> ExprType -> Boolean
isNonNullElemType knownDataAdts = case _ of
  Int -> true
  Number -> true
  String -> true
  Char -> true
  Boolean -> true
  Array _ -> true
  Record _ -> true
  Func _ _ -> true
  ty | isBinaryBytesType ty -> true
  ADT name _ _ -> isKnownDataAdt name || Set.member name knownDataAdts
  _ -> false

anyTypedMatch :: (ExprType -> Boolean) -> TcoExpr -> Boolean
anyTypedMatch matchTy = go
  where
  go (TcoExpr _ (Syn.Typed ty inner)) = matchTy ty || go inner
  go _ = false

isNonNullArrayElem :: Set String -> TcoExpr -> TcoExpr -> Boolean
isNonNullArrayElem knownDataAdts val xs = anyTypedMatch matchTy val || anyTypedMatch matchTy xs
  where
  matchTy = case _ of
    ADT "Data.Maybe.Maybe" _ [ elem ] -> isNonNullElemType knownDataAdts elem
    Array elem -> isNonNullElemType knownDataAdts elem
    _ -> false

isNonNullSTPeekElem :: Set String -> TcoExpr -> TcoExpr -> Boolean
isNonNullSTPeekElem knownDataAdts val xs = anyTypedMatch matchTy val || anyTypedMatch matchTy xs
  where
  matchTy = case _ of
    ADT "Data.Maybe.Maybe" _ [ elem ] -> isNonNullElemType knownDataAdts elem
    ADT _ _ [ _, ADT "Data.Maybe.Maybe" _ [ elem ] ] -> isNonNullElemType knownDataAdts elem
    ADT _ _ [ ADT "Data.Maybe.Maybe" _ [ elem ] ] -> isNonNullElemType knownDataAdts elem
    ADT "Data.Array.ST.Internal.STArray" _ [ _, elem ] -> isNonNullElemType knownDataAdts elem
    ADT "Data.Array.ST.STArray" _ [ _, elem ] -> isNonNullElemType knownDataAdts elem
    Array elem -> isNonNullElemType knownDataAdts elem
    _ -> false

-- | True when a PureScript type denotes raw bytes backed natively by a binary
-- | PHP `string`: `Data.ArrayBuffer.Types.ArrayBuffer` or
-- | `Data.ArrayBuffer.Types.Uint8Array` (`ArrayView Uint8`).
isBinaryBytesType :: ExprType -> Boolean
isBinaryBytesType = go
  where
  go = case _ of
    ForAll _ inner -> go inner
    ADT _ [ "Data", "ArrayBuffer", "Types", "ArrayBuffer" ] [] -> true
    ADT _ [ "Data", "ArrayBuffer", "Types", "Uint8Array" ] [] -> true
    ADT _ [ "Data", "ArrayBuffer", "Types", "ArrayView" ] [ elem ] -> isUint8Tag elem
    TypeApp (ADT _ [ "Data", "ArrayBuffer", "Types", "ArrayView" ] []) [ elem ] -> isUint8Tag elem
    _ -> false
  isUint8Tag = case _ of
    ForAll _ inner -> isUint8Tag inner
    ADT _ [ "Data", "ArrayBuffer", "Types", "Uint8" ] [] -> true
    _ -> false

-- | Scalar and native binary byte types become PHP signature checks. An empty
-- | string omits the PHP type declaration at this boundary.
exprTypeToPhpType :: ExprType -> String
exprTypeToPhpType = case _ of
  Int -> "int"
  Number -> "float"
  String -> "string"
  Boolean -> "bool"
  ty | isBinaryBytesType ty -> "string"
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
