-- | Generate legacy `$exports`-table PHP wrappers and exact-arity helpers.
module Phpurs.Foreign.Legacy
  ( ForeignBinding
  , genNativeWrapper
  ) where

import Prelude

import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.String as String
import Phpurs.Foreign.Conversion (ForeignSignature, adaptAssign, adaptReturn)
import Phpurs.Foreign.Wrapper
  ( genOverApp
  , genPublicWrapper
  , genZeroArgGetter
  , globalSlotExpr
  , wrapperParts
  )
import Phpurs.PhpAst (exactSuffix)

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

genZeroArgNativeWrapper :: ForeignBinding -> String
genZeroArgNativeWrapper { globalKey, funcName, ffiBaseVar, exportKey, missingForeign, signature } =
  let
    globalValue = globalSlotExpr globalKey
    hasExport base = "\\array_key_exists(" <> exportKey <> ", " <> base <> ")"
    exportValue base = base <> "[" <> exportKey <> "]"
  in
    -- Values are adapted once when the export is captured. An absent export
    -- has no global slot.
    genZeroArgGetter funcName globalKey missingForeign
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

-- | Emit the public PHP wrapper (and optional `__phpurs_exact` companion) for a
-- | legacy `$exports`-table binding.
genNativeWrapper :: Boolean -> ForeignBinding -> String
genNativeWrapper emitExact binding =
  if Array.null binding.signature.args then genZeroArgNativeWrapper binding
  else
    let
      parts = wrapperParts binding.signature
      lookupAndCall = buildLookupAndCall binding parts.callArgsStr
      adapted = lookupAndCall <> adaptAssign binding.signature.ret
    in
      genPublicWrapper
        { funcName: binding.funcName
        , globalKey: binding.globalKey
        , parts
        , emitExact
        , exactBody: adapted <> "  return $__ret;\n"
        , partialFastPath: genPartialFastPath emitExact binding.funcName parts.arity
            parts.callArgsStr
            (parts.retPhpTy /= "")
        , inlineBody: adapted <> genOverApp parts.arity parts.retPhpTy
        }
