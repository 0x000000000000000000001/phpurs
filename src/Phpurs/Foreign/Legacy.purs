-- | Generate legacy `$exports`-table PHP wrappers and exact-arity helpers.
module Phpurs.Foreign.Legacy
  ( ForeignBinding
  , genNativeWrapper
  ) where

import Prelude

import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.String as String
import Phpurs.CodeGen.Types (exprTypeToPhpType)
import Phpurs.Foreign.Idiomatic
  ( ForeignSignature
  , adaptReturn
  , applyConversion
  , conversionFor
  )
import Phpurs.Printer.Context (exactSuffix)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.CoreFn (ExprType)

-- | The export key and native function name have different PHP escaping rules.
-- | A missing FFI base means the wrapper has no export table to capture.
type ForeignBinding =
  { identName :: String
  , globalKey :: String
  , funcName :: String
  , ffiBaseVar :: Maybe String
  , exportKey :: String
  , missingForeign :: String
  , signature :: ForeignSignature
  }

formatLegacyParam :: Boolean -> Int -> ExprType -> String
formatLegacyParam withDefault i ty =
  let
    phpTy = exprTypeToPhpType ty
  in
    (if phpTy == "" || i > 0 then "" else phpTy <> " ") <> "$v" <> show i
      <> (if withDefault && i > 0 then " = null" else "")

genZeroArgNativeWrapper :: ForeignBinding -> String
genZeroArgNativeWrapper { globalKey, funcName, ffiBaseVar, exportKey, missingForeign, signature } =
  let
    globalValue = "$GLOBALS['" <> globalKey <> "']"
    hasExport base = "\\array_key_exists(" <> exportKey <> ", " <> base <> ")"
    exportValue base = base <> "[" <> exportKey <> "]"
  in
    -- Values are adapted once when the export is captured. An absent export
    -- has no global slot. The printer uses ?? to call this getter only for
    -- absent or null slots; array_key_exists preserves an exported null.
    "function " <> funcName <> "() {\n"
      <> "  return \\array_key_exists('"
      <> globalKey
      <> "', $GLOBALS) ? "
      <> globalValue
      <> " : ("
      <> missingForeign
      <> ");\n"
      <> "}\n"
      <> case ffiBaseVar of
        Just base -> "if (" <> hasExport base <> ") {\n  " <> globalValue <> " = "
          <> adaptReturn signature.ret (exportValue base)
          <> ";\n} else {\n  unset("
          <> globalValue
          <> ");\n}\n"
        Nothing -> "unset(" <> globalValue <> ");\n"

buildLookupAndCall :: ForeignBinding -> String -> String
buildLookupAndCall { ffiBaseVar, exportKey, missingForeign } callArgsStr =
  case ffiBaseVar of
    Just name ->
      let
        hasExport = "\\array_key_exists(" <> exportKey <> ", " <> name <> ")"
        exportValue = name <> "[" <> exportKey <> "]"
        ffiValue = "(" <> hasExport <> " ? " <> exportValue <> " : (" <> missingForeign <> "))"
      in
        "  static $f = null;\n"
          <> "  if ($f === null) {\n"
          <> "    global "
          <> name
          <> ";\n"
          <> "    $f = "
          <> ffiValue
          <> ";\n"
          <> "  }\n"
          <> "  $__ret = $f("
          <> callArgsStr
          <> ");\n"
    Nothing -> "  " <> missingForeign <> ";\n"

genExactNativeFn :: ForeignBinding -> String -> String -> String -> String
genExactNativeFn binding exactArgsStr exactRetTypeSig lookupAndCall =
  let
    adaptation = case conversionFor binding.signature.ret of
      Nothing -> ""
      Just conversion -> "  $__ret = " <> applyConversion conversion "$__ret" <> ";\n"
  in
    "function " <> binding.funcName <> exactSuffix <> "("
      <> exactArgsStr
      <> ")"
      <> exactRetTypeSig
      <> " {\n"
      <> lookupAndCall
      <> adaptation
      <> "  return $__ret;\n"
      <> "}\n"

retWrapExpr :: Boolean -> String -> String -> String
retWrapExpr retIsTyped nVar rVar =
  if retIsTyped then "return " <> rVar <> ";"
  else "return " <> nVar <> " > 1 ? " <> rVar
    <> "(...\\array_slice(\\func_get_args(), 1)) : "
    <> rVar
    <> ";"

genStepOneOfThree :: String -> Boolean -> String
genStepOneOfThree exactCall retIsTyped =
  let
    retWrap2 =
      if retIsTyped then "return $__r;"
      else "return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
  in
    "  if ($__num === 1) {\n"
      <> "    return function($v1, $v2 = null) use ($v0) { $__n = \\func_num_args(); "
      <> "if ($__n < 2) { return function($v2) use ($v0, $v1) { $__n = \\func_num_args(); $__r = "
      <> exactCall
      <> "; "
      <> retWrapExpr retIsTyped "$__n" "$__r"
      <> " }; } $__r = "
      <> exactCall
      <> "; "
      <> retWrap2
      <> " };\n"
      <> "  }\n"

genPartialFastPath :: Boolean -> String -> Int -> String -> Boolean -> String
genPartialFastPath emitExact funcName arity callArgsStr retIsTyped =
  if not emitExact || arity < 2 then ""
  else
    let
      lastArg = "$v" <> show (arity - 1)
      capturedLast = String.joinWith ", "
        (map (\i -> "$v" <> show i) (Array.range 0 (arity - 2)))
      exactCall = funcName <> exactSuffix <> "(" <> callArgsStr <> ")"
      stepLast =
        "  if ($__num === " <> show (arity - 1) <> ") {\n"
          <> "    return function("
          <> lastArg
          <> ") use ("
          <> capturedLast
          <> ") { $__n = \\func_num_args(); $__r = "
          <> exactCall
          <> "; "
          <> retWrapExpr retIsTyped "$__n" "$__r"
          <> " };\n"
          <> "  }\n"
      stepOneOfThree = if arity == 3 then genStepOneOfThree exactCall retIsTyped else ""
    in
      stepLast <> stepOneOfThree

genFallbackStr :: String -> Int -> String -> String
genFallbackStr funcName arity partialFastPath =
  "  $__num = \\func_num_args();\n"
    <> partialFastPath
    <> "  if ($__num < "
    <> show arity
    <> ") {\n"
    <> "    $__fn = "
    <> funcName
    <> "(...);\n"
    <> "    return \\"
    <> RuntimeNames.curryFallback
    <> "($__fn, \\func_get_args(), "
    <> show arity
    <> ");\n"
    <> "  }\n"

genNativeWrapper :: Boolean -> ForeignBinding -> String
genNativeWrapper emitExact binding =
  let
    flat = binding.signature
    arity = Array.length flat.args
  in
    if arity <= 0 then genZeroArgNativeWrapper binding
    else
      let
        argsStr = String.joinWith ", " (Array.mapWithIndex (formatLegacyParam true) flat.args)
        exactArgsStr = String.joinWith ", " (Array.mapWithIndex (formatLegacyParam false) flat.args)
        callArgsStr = String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (arity - 1)))
        retPhpTy = exprTypeToPhpType flat.ret
        retTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy <> "|\\Closure"
        exactRetTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy
        lookupAndCall = buildLookupAndCall binding callArgsStr
        exactFn =
          if emitExact then genExactNativeFn binding exactArgsStr exactRetTypeSig lookupAndCall
          else ""
        partialFastPath = genPartialFastPath emitExact binding.funcName arity callArgsStr
          (retPhpTy /= "")
        fallbackStr = genFallbackStr binding.funcName arity partialFastPath
        wrapperBody =
          if emitExact then
            "  $__ret = " <> binding.funcName <> exactSuffix <> "(" <> callArgsStr <> ");\n"
              <> genForeignOverApp flat
          else
            lookupAndCall <> genForeignReturn flat
      in
        exactFn
          <> "function "
          <> binding.funcName
          <> "("
          <> argsStr
          <> ")"
          <> retTypeSig
          <> " {\n"
          <> fallbackStr
          <> wrapperBody
          <> "}\n"
          <> "$GLOBALS['"
          <> binding.globalKey
          <> "'] = "
          <> binding.funcName
          <> "(...);\n"

-- | Match generated functions: adapt the saturated result once, then apply any
-- | remaining arguments when a polymorphic return was instantiated to a function.
genForeignReturn :: ForeignSignature -> String
genForeignReturn signature =
  let
    adaptation = case conversionFor signature.ret of
      Nothing -> ""
      Just conversion -> "  $__ret = " <> applyConversion conversion "$__ret" <> ";\n"
  in
    adaptation <> genForeignOverApp signature

genForeignOverApp :: ForeignSignature -> String
genForeignOverApp signature =
  if exprTypeToPhpType signature.ret /= "" then "  return $__ret;\n"
  else
    let
      arity = show (Array.length signature.args)
    in
      "  return " <> arity
        <> " < $__num ? $__ret(...\\array_slice(\\func_get_args(), "
        <> arity
        <> ")) : $__ret;\n"
