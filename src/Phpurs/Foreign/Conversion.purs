-- | Shared foreign module types, return-value boundary conversions, signature
-- | flattening, parameter formatting, and arity-table helpers.
module Phpurs.Foreign.Conversion
  ( Conversion(..)
  , ForeignModule
  , ForeignSignature
  , adaptAssign
  , adaptAssignInline
  , adaptReturn
  , applyConversion
  , arityEntry
  , conversionCallable
  , conversionFor
  , exactWrapperNames
  , flattenFuncType
  , formatForeignParam
  , missingForeignExpr
  , stripForAll
  , module BinaryTypes
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Types (exprTypeToPhpType, isBinaryBytesType)
import Phpurs.CodeGen.Types (isBinaryBytesType) as BinaryTypes
import Phpurs.PhpAst (PhpExpr(..), exactSuffix, foreignValueArity)
import Phpurs.Printer.Expr (printExpr)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.CoreFn (ExprType(..))

-- | Compiled PHP foreign module output shared by idiomatic and legacy paths.
type ForeignModule = { arities :: Map String Int, code :: String, errors :: Array String }

-- | Flattened PureScript foreign function signature (parameter types and result).
type ForeignSignature = { args :: Array ExprType, ret :: ExprType }

-- | Boundary adaptation derived from the foreign import type.
data Conversion
  = ConvertDirect String
  | ConvertAdaptFn Int
  | ConvertEffect Conversion
  | ConvertPromise Conversion
  | ConvertAff Conversion

-- | Determine the runtime boundary conversion required for a PureScript return type.
-- | Binary byte buffers (`ArrayBuffer`, `Uint8Array`) stay raw PHP `string`s
-- | without UTF-8 encoding or runtime conversion.
conversionFor :: ExprType -> Maybe Conversion
conversionFor ty = case stripForAll ty of
  Any -> Just (ConvertDirect RuntimeNames.value)
  Record _ -> Just (ConvertDirect RuntimeNames.record)
  t | isBinaryBytesType t -> Nothing
  Array inner -> case conversionFor inner of
    Just (ConvertDirect _) -> Just (ConvertDirect RuntimeNames.value)
    _ -> Nothing
  ADT _ fqn [ inner ]
    | fqn == [ "Effect", "Effect" ] -> ConvertEffect <$> conversionFor inner
    | fqn == [ "Promise", "Internal", "Promise" ] -> ConvertPromise <$> conversionFor inner
    | fqn == [ "Effect", "Aff", "Compat", "EffectFnAff" ] -> ConvertAff <$> conversionFor inner
  Func _ _ ->
    let
      flat = flattenFuncType ty
      arity = Array.length flat.args
      retNeedsConvert = isJust (conversionFor flat.ret)
    in
      if arity >= 2 || retNeedsConvert then
        Just (ConvertAdaptFn (if retNeedsConvert then 0 else arity))
      else
        Nothing
  _ -> Nothing

-- | Wrap a PHP expression in the runtime helper corresponding to `Conversion`.
applyConversion :: Conversion -> String -> String
applyConversion conversion expr = case conversion of
  ConvertDirect helper -> "\\" <> helper <> "(" <> expr <> ")"
  ConvertAdaptFn 0 -> "\\" <> RuntimeNames.adaptFn <> "(" <> expr <> ")"
  ConvertAdaptFn arity -> "\\" <> RuntimeNames.adaptFn <> "(" <> expr <> ", " <> show arity <> ")"
  ConvertEffect inner -> "\\" <> RuntimeNames.effectMap <> "(" <> expr <> ", "
    <> conversionCallable inner
    <> ")"
  ConvertPromise inner -> "\\" <> RuntimeNames.promiseMap <> "(" <> expr <> ", "
    <> conversionCallable inner
    <> ")"
  ConvertAff inner -> "\\" <> RuntimeNames.affMap <> "(" <> expr <> ", "
    <> conversionCallable inner
    <> ")"

-- | Render a `Conversion` as a PHP callable argument (helper name or closure).
conversionCallable :: Conversion -> String
conversionCallable conversion = case conversion of
  ConvertDirect helper -> "'" <> helper <> "'"
  ConvertAdaptFn 0 -> "'" <> RuntimeNames.adaptFn <> "'"
  _ -> "function($__value) { return " <> applyConversion conversion "$__value" <> "; }"

-- | Adapt a PHP expression directly when its PureScript return type needs conversion.
adaptReturn :: ExprType -> String -> String
adaptReturn ty expr = case conversionFor ty of
  Just conversion -> applyConversion conversion expr
  Nothing -> expr

-- | Emit an indented statement converting `$__ret` in place when needed.
adaptAssign :: ExprType -> String
adaptAssign ty = case conversionFor ty of
  Nothing -> ""
  Just conv -> "  $__ret = " <> applyConversion conv "$__ret" <> ";\n"

-- | Emit an inline statement fragment converting `$__ret` in place when needed.
adaptAssignInline :: ExprType -> String
adaptAssignInline ty = case conversionFor ty of
  Nothing -> ""
  Just conv -> "$__ret = " <> applyConversion conv "$__ret" <> "; "

-- | Peel all outer `ForAll` quantifiers from a PureScript type.
stripForAll :: ExprType -> ExprType
stripForAll (ForAll _ t) = stripForAll t
stripForAll t = t

-- | Flatten nested `Func` arrows (ignoring intervening `ForAll`s) into a single
-- | argument list and return type.
flattenFuncType :: ExprType -> ForeignSignature
flattenFuncType ty = case stripForAll ty of
  Func args ret ->
    let
      inner = flattenFuncType ret
    in
      { args: args <> inner.args, ret: inner.ret }
  other -> { args: [], ret: other }

-- | Format parameter `i` of a foreign wrapper. Only parameter 0 receives a PHP
-- | scalar typehint so partial applications can omit trailing arguments.
formatForeignParam :: Boolean -> Int -> ExprType -> String
formatForeignParam withDefault i ty =
  let
    phpTy = exprTypeToPhpType ty
  in
    (if phpTy == "" || i > 0 then "" else phpTy <> " ") <> "$v" <> show i
      <> (if withDefault && i > 0 then " = null" else "")

-- | Compute the set of `funcName`s eligible for a private `__phpurs_exact`
-- | companion without colliding with another export's PHP function name.
exactWrapperNames
  :: forall r
   . Array { funcName :: String, signature :: ForeignSignature | r }
  -> Set String
exactWrapperNames bindings =
  let
    allFuncNames = Set.fromFoldable (map _.funcName bindings)
    canEmit b =
      not (Array.null b.signature.args)
        && not (Set.member (b.funcName <> exactSuffix) allFuncNames)
  in
    Set.fromFoldable
      (Array.mapMaybe (\b -> if canEmit b then Just b.funcName else Nothing) bindings)

-- | Compute the arity-table entry for a foreign binding. Zero-argument values
-- | carry `foreignValueArity`; positive entries have a companion exact helper,
-- | while `-(n) - 1` marks a multi-argument wrapper without an exact helper.
arityEntry
  :: forall r
   . Set String
  -> { globalKey :: String, funcName :: String, signature :: ForeignSignature | r }
  -> Tuple String Int
arityEntry exactNames binding =
  Tuple binding.globalKey
    ( if Array.null binding.signature.args then foreignValueArity
      else
        let
          n = Array.length binding.signature.args
        in
          if Set.member binding.funcName exactNames then n else -(n) - 1
    )

-- | Build the demand-driven PHP throw expression for an absent foreign export.
missingForeignExpr :: String -> String -> String
missingForeignExpr modName ident =
  "throw new \\RuntimeException("
    <> printExpr Map.empty (PhpString ("Missing PHP FFI export: " <> modName <> "." <> ident))
    <> ")"
