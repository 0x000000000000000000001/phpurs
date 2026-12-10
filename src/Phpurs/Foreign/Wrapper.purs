-- | Shared PHP wrapper scaffolding (zero-arg getters, exact helpers,
-- | under-application fallback, and over-application tails) for foreign exports.
module Phpurs.Foreign.Wrapper
  ( WrapperParts
  , genExactFn
  , genOverApp
  , genPublicWrapper
  , genUnderApp
  , genZeroArgGetter
  , globalSlotExpr
  , wrapperParts
  ) where

import Prelude

import Data.Array as Array
import Data.String as String
import Phpurs.CodeGen.Types (exprTypeToPhpType)
import Phpurs.Foreign.Conversion (ForeignSignature, formatForeignParam)
import Phpurs.PhpAst (exactSuffix)
import Phpurs.RuntimeNames as RuntimeNames

-- | Precomputed PHP signature fragments shared by public and exact wrappers.
type WrapperParts =
  { arity :: Int
  , argsStr :: String
  , exactArgsStr :: String
  , callArgsStr :: String
  , retPhpTy :: String
  , retTypeSig :: String
  , exactRetTypeSig :: String
  }

-- | Format the parameter lists, forwarding arguments, and return-type
-- | annotations for a multi-argument foreign signature.
wrapperParts :: ForeignSignature -> WrapperParts
wrapperParts signature =
  let
    arity = Array.length signature.args
    retPhpTy = exprTypeToPhpType signature.ret
  in
    { arity
    , argsStr: String.joinWith ", " (Array.mapWithIndex (formatForeignParam true) signature.args)
    , exactArgsStr: String.joinWith ", "
        (Array.mapWithIndex (formatForeignParam false) signature.args)
    , callArgsStr: String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (arity - 1)))
    , retPhpTy
    , retTypeSig: if retPhpTy == "" then "" else ": " <> retPhpTy <> "|\\Closure"
    , exactRetTypeSig: if retPhpTy == "" then "" else ": " <> retPhpTy
    }

-- | Render the `$GLOBALS['...']` slot expression for a mangled global key.
globalSlotExpr :: String -> String
globalSlotExpr globalKey = "$GLOBALS['" <> globalKey <> "']"

-- | Emit the demand-checked zero-argument getter for a foreign value export.
-- | The printer uses `??` to invoke this getter only for absent or null slots;
-- | `array_key_exists` preserves an explicitly exported `null`.
genZeroArgGetter :: String -> String -> String -> String
genZeroArgGetter funcName globalKey missingForeign =
  "function " <> funcName <> "() {\n"
    <> "  return \\array_key_exists('"
    <> globalKey
    <> "', $GLOBALS) ? "
    <> globalSlotExpr globalKey
    <> " : ("
    <> missingForeign
    <> ");\n"
    <> "}\n"

-- | Emit a private `__phpurs_exact` companion function wrapping `bodyStmts`.
genExactFn :: String -> String -> String -> String -> String
genExactFn funcName exactArgsStr exactRetTypeSig bodyStmts =
  "function " <> funcName <> exactSuffix <> "("
    <> exactArgsStr
    <> ")"
    <> exactRetTypeSig
    <> " {\n"
    <> bodyStmts
    <> "}\n"

-- | Emit the argument-count check, optional partial-application fast path, and
-- | `phpurs_curry_fallback` branch for under-applied calls.
genUnderApp :: String -> Int -> String -> String
genUnderApp funcName arity partialFastPath =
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

-- | Emit the return tail of a public foreign wrapper, forwarding surplus
-- | arguments when the return type is not proven to be a PHP scalar.
genOverApp :: Int -> String -> String
genOverApp arity retPhpTy =
  if retPhpTy /= "" then "  return $__ret;\n"
  else
    let
      n = show arity
    in
      "  return " <> n
        <> " < $__num ? $__ret(...\\array_slice(\\func_get_args(), "
        <> n
        <> ")) : $__ret;\n"

-- | Emit a multi-argument public wrapper, its optional `__phpurs_exact`
-- | companion, and its `$GLOBALS[...]` first-class callable registration.
genPublicWrapper
  :: { funcName :: String
     , globalKey :: String
     , parts :: WrapperParts
     , emitExact :: Boolean
     , exactBody :: String
     , partialFastPath :: String
     , inlineBody :: String
     }
  -> String
genPublicWrapper { funcName, globalKey, parts, emitExact, exactBody, partialFastPath, inlineBody } =
  let
    exactFn =
      if emitExact then genExactFn funcName parts.exactArgsStr parts.exactRetTypeSig exactBody
      else ""
    wrapperBody =
      if emitExact then
        "  $__ret = " <> funcName <> exactSuffix <> "(" <> parts.callArgsStr <> ");\n"
          <> genOverApp parts.arity parts.retPhpTy
      else
        inlineBody
  in
    exactFn
      <> "function "
      <> funcName
      <> "("
      <> parts.argsStr
      <> ")"
      <> parts.retTypeSig
      <> " {\n"
      <> genUnderApp funcName parts.arity partialFastPath
      <> wrapperBody
      <> "}\n"
      <> globalSlotExpr globalKey
      <> " = "
      <> funcName
      <> "(...);\n"
