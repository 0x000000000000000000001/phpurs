-- | Idiomatic PHP FFI bridge: maps ordinary PHP `function` / `const` files
-- | directly onto PureScript pure, `Effect`, `EffectFnAff`, and callback contracts.
module Phpurs.Foreign.Idiomatic
  ( genIdiomaticForeign
  , module PublicTypes
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Types (exprTypeToPhpType)
import Phpurs.Foreign.IdiomaticTypes
  ( CancelMode(..)
  , Contract(..)
  , IdiomaticBinding
  , MatchedDecl(..)
  , adaptAssign
  , adaptAssignInline
  , adaptReturn
  , buildUseClause
  , callbackArgExpr
  , classifyContract
  , conversionCallable
  , conversionFor
  , detectCancelMode
  , flattenFuncType
  , formatIdiomaticParam
  , isUnitType
  , isVoidPhpReturn
  , matchDecl
  , validateBinding
  )
import Phpurs.Foreign.IdiomaticTypes
  ( Conversion(..)
  , ForeignSignature
  , adaptReturn
  , applyConversion
  , conversionCallable
  , conversionFor
  , flattenFuncType
  , stripForAll
  ) as PublicTypes
import Phpurs.Foreign.PhpScan (ParsedPhpFfi, PhpFuncDecl)
import Phpurs.PhpAst (PhpExpr(..), foreignValueArity)
import Phpurs.Printer (printExpr, safeFuncName, safeName)
import Phpurs.Printer.Context (exactSuffix)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName(..))

genIdiomaticForeign
  :: { moduleName :: ModuleName
     , bindings :: Map Ident (Maybe ExprType)
     , parsed :: ParsedPhpFfi
     }
  -> { arities :: Map String Int, code :: String, errors :: Array String }
genIdiomaticForeign { moduleName: ModuleName name, bindings, parsed } =
  let
    phpModName = String.replaceAll (Pattern ".") (Replacement "_") name
    ffiNs = String.replaceAll (Pattern ".") (Replacement "\\") name <> "\\Ffi"
    prepared = map (prepareOne name phpModName ffiNs parsed) (Map.toUnfoldable bindings :: Array _)
    allFuncNames = map _.funcName prepared
    hasExactFor b =
      not (Array.null b.signature.args)
        && not (Array.elem (b.funcName <> exactSuffix) allFuncNames)
    errors = Array.concatMap validateBinding prepared
    preamble = "namespace " <> ffiNs <> " {\n" <> parsed.body <> "\n}"
    wrappers = String.joinWith "\n" (map (\b -> genIdiomaticWrapper (hasExactFor b) b) prepared)
    code = RuntimeNames.ffiPreambleMarker <> preamble <> RuntimeNames.ffiBodyMarker <> wrappers <>
      "\n"
    arities = Map.fromFoldable
      ( map
          ( \b -> Tuple b.globalKey
              ( if Array.null b.signature.args then foreignValueArity
                else
                  let
                    n = Array.length b.signature.args
                  in
                    if hasExactFor b then n else -(n) - 1
              )
          )
          prepared
      )
  in
    { arities, code, errors }

prepareOne
  :: String -> String -> String -> ParsedPhpFfi -> Tuple Ident (Maybe ExprType) -> IdiomaticBinding
prepareOne modName phpModName ffiNs parsed (Tuple (Ident ident) type_) =
  let
    fullName = phpModName <> "_" <> ident
    signature = flattenFuncType (fromMaybe Any type_)
    contract = classifyContract modName signature.args signature.ret
    matched = matchDecl parsed ident
    cancelMode = case matched, contract of
      MatchFunc fn, AffContract _ -> detectCancelMode parsed.useAliases fn
      _, _ -> NoCancel
  in
    { identName: ident
    , modName
    , globalKey: safeName fullName
    , funcName: safeFuncName fullName
    , ffiNs
    , missingForeign: "throw new \\RuntimeException("
        <> printExpr Map.empty (PhpString ("Missing PHP FFI export: " <> modName <> "." <> ident))
        <> ")"
    , signature
    , contract
    , matched
    , cancelMode
    }

buildCallExpr :: IdiomaticBinding -> PhpFuncDecl -> Array String -> String
buildCallExpr b fn prefixArgs =
  let
    target = "\\" <> b.ffiNs <> "\\" <> fn.phpName
    psArgs = Array.mapWithIndex callbackArgExpr b.signature.args
  in
    target <> "(" <> String.joinWith ", " (prefixArgs <> psArgs) <> ")"

genBodyStmts :: IdiomaticBinding -> String
genBodyStmts b = case b.matched of
  MatchMissing -> "  " <> b.missingForeign <> ";\n"
  MatchDuplicate -> "  " <> b.missingForeign <> ";\n"
  MatchConst c ->
    let
      target = "\\" <> b.ffiNs <> "\\" <> c.phpName
    in
      "  return " <> adaptReturn b.signature.ret target <> ";\n"
  MatchFunc fn -> case b.contract of
    PureContract retTy ->
      "  $__ret = " <> buildCallExpr b fn [] <> ";\n"
        <> adaptAssign retTy
        <> "  return $__ret;\n"
    EffectContract innerTy ->
      let
        useClause = buildUseClause (Array.length b.signature.args)
        innerBody =
          if isUnitType innerTy || isVoidPhpReturn fn then
            buildCallExpr b fn [] <> "; return $GLOBALS['Data_Unit_unit'] ?? null;"
          else
            "$__ret = " <> buildCallExpr b fn [] <> "; " <> adaptAssignInline innerTy <>
              "return $__ret;"
      in
        "  return static function ()" <> useClause <> " { " <> innerBody <> " };\n"
    AffContract innerTy ->
      "  return " <> buildAffExpr b fn innerTy <> ";\n"
    UncurriedContract _ _ ->
      "  return " <> buildCallExpr b fn [] <> ";\n"

buildAffExpr :: IdiomaticBinding -> PhpFuncDecl -> ExprType -> String
buildAffExpr b fn innerTy =
  let
    useClause = buildUseClause (Array.length b.signature.args)
    mapArg = case conversionFor innerTy of
      Just conv -> conversionCallable conv
      Nothing -> "null"
    callWith prefix =
      if isUnitType innerTy || isVoidPhpReturn fn then
        buildCallExpr b fn prefix <> "; return $GLOBALS['Data_Unit_unit'] ?? null;"
      else
        "return " <> buildCallExpr b fn prefix <> ";"
  in
    case b.cancelMode of
      CancelAmp ->
        "\\" <> RuntimeNames.aff <> "(static function (\\" <> RuntimeNames.cancelTokenClass
          <> " $__ct)"
          <> useClause
          <> " { "
          <> callWith [ "$__ct->toAmp()" ]
          <> " }, "
          <> mapArg
          <> ", true)"
      CancelToken ->
        "\\" <> RuntimeNames.aff <> "(static function (\\" <> RuntimeNames.cancelTokenClass
          <> " $__ct)"
          <> useClause
          <> " { "
          <> callWith [ "$__ct" ]
          <> " }, "
          <> mapArg
          <> ", true)"
      NoCancel ->
        "\\" <> RuntimeNames.aff <> "(static function ()" <> useClause <> " { " <> callWith []
          <> " }, "
          <> mapArg
          <> ", false)"

genZeroArgEffect :: IdiomaticBinding -> PhpFuncDecl -> ExprType -> String
genZeroArgEffect b fn innerTy =
  let
    innerBody =
      if isUnitType innerTy || isVoidPhpReturn fn then
        "\\" <> b.ffiNs <> "\\" <> fn.phpName <> "(); return $GLOBALS['Data_Unit_unit'] ?? null;"
      else
        "$__ret = \\" <> b.ffiNs <> "\\" <> fn.phpName <> "(); "
          <> adaptAssignInline innerTy
          <> "return $__ret;"
  in
    "static function () { " <> innerBody <> " }"

genZeroArgUncurried :: IdiomaticBinding -> PhpFuncDecl -> Array ExprType -> ExprType -> String
genZeroArgUncurried b fn uncArgs uncRet =
  let
    k = Array.length uncArgs
    paramsStr = String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (k - 1)))
    callArgs = String.joinWith ", " (Array.mapWithIndex callbackArgExpr uncArgs)
    callExpr = "\\" <> b.ffiNs <> "\\" <> fn.phpName <> "(" <> callArgs <> ")"
    bodyStr =
      if isUnitType uncRet || isVoidPhpReturn fn then
        callExpr <> "; return $GLOBALS['Data_Unit_unit'] ?? null;"
      else
        "$__ret = " <> callExpr <> "; " <> adaptAssignInline uncRet <> "return $__ret;"
  in
    "static function (" <> paramsStr <> ") { " <> bodyStr <> " }"

genZeroArgValue :: IdiomaticBinding -> String
genZeroArgValue b =
  let
    globalSlot = "$GLOBALS['" <> b.globalKey <> "']"
    getter =
      "function " <> b.funcName <> "() {\n"
        <> "  return \\array_key_exists('"
        <> b.globalKey
        <> "', $GLOBALS) ? "
        <> globalSlot
        <> " : ("
        <> b.missingForeign
        <> ");\n"
        <> "}\n"
  in
    case b.matched of
      MatchMissing -> getter <> "unset(" <> globalSlot <> ");\n"
      MatchDuplicate -> getter <> "unset(" <> globalSlot <> ");\n"
      MatchConst c ->
        getter <> globalSlot <> " = "
          <> adaptReturn b.signature.ret ("\\" <> b.ffiNs <> "\\" <> c.phpName)
          <> ";\n"
      MatchFunc fn -> case b.contract of
        PureContract retTy ->
          getter <> globalSlot <> " = "
            <> adaptReturn retTy ("\\" <> b.ffiNs <> "\\" <> fn.phpName <> "()")
            <> ";\n"
        EffectContract innerTy ->
          getter <> globalSlot <> " = " <> genZeroArgEffect b fn innerTy <> ";\n"
        AffContract innerTy ->
          getter <> globalSlot <> " = " <> buildAffExpr b fn innerTy <> ";\n"
        UncurriedContract uncArgs uncRet ->
          getter <> globalSlot <> " = " <> genZeroArgUncurried b fn uncArgs uncRet <> ";\n"

genExactIdiomaticFn :: IdiomaticBinding -> String -> String -> String
genExactIdiomaticFn b exactArgsStr exactRetTypeSig =
  "function " <> b.funcName <> exactSuffix <> "("
    <> exactArgsStr
    <> ")"
    <> exactRetTypeSig
    <> " {\n"
    <> genBodyStmts b
    <> "}\n"

genIdiomaticUnderApp :: String -> Int -> String
genIdiomaticUnderApp funcName arity =
  "  $__num = \\func_num_args();\n"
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

genIdiomaticOverApp :: Int -> String -> String
genIdiomaticOverApp arity retPhpTy =
  if retPhpTy /= "" then "  return $__ret;\n"
  else "  return " <> show arity
    <> " < $__num ? $__ret(...\\array_slice(\\func_get_args(), "
    <> show arity
    <> ")) : $__ret;\n"

genIdiomaticWrapper :: Boolean -> IdiomaticBinding -> String
genIdiomaticWrapper emitExact b =
  let
    arity = Array.length b.signature.args
  in
    if arity <= 0 then genZeroArgValue b
    else
      let
        argsStr = String.joinWith ", "
          (Array.mapWithIndex (formatIdiomaticParam true) b.signature.args)
        exactArgsStr = String.joinWith ", "
          (Array.mapWithIndex (formatIdiomaticParam false) b.signature.args)
        callArgsStr = String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (arity - 1)))
        retPhpTy = exprTypeToPhpType b.signature.ret
        retTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy <> "|\\Closure"
        exactRetTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy
        exactFn = if emitExact then genExactIdiomaticFn b exactArgsStr exactRetTypeSig else ""
        wrapperCall =
          if emitExact then
            "  $__ret = " <> b.funcName <> exactSuffix <> "(" <> callArgsStr <> ");\n"
              <> genIdiomaticOverApp arity retPhpTy
          else
            genBodyStmts b
      in
        exactFn
          <> "function "
          <> b.funcName
          <> "("
          <> argsStr
          <> ")"
          <> retTypeSig
          <> " {\n"
          <> genIdiomaticUnderApp b.funcName arity
          <> wrapperCall
          <> "}\n"
          <> "$GLOBALS['"
          <> b.globalKey
          <> "'] = "
          <> b.funcName
          <> "(...);\n"
