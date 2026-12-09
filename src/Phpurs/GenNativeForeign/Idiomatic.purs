-- | Idiomatic PHP FFI bridge: maps ordinary PHP `function` / `const` files
-- | directly onto PureScript pure, `Effect`, `EffectFnAff`, and callback contracts.
module Phpurs.GenNativeForeign.Idiomatic
  ( Conversion(..)
  , ForeignSignature
  , adaptReturn
  , applyConversion
  , conversionCallable
  , conversionFor
  , flattenFuncType
  , genIdiomaticForeign
  , stripForAll
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Types (exprTypeToPhpType)
import Phpurs.GenNativeForeign.PhpScan (ParsedPhpFfi, PhpConstDecl, PhpFuncDecl, resolvePhpType)
import Phpurs.PhpAst (PhpExpr(..), foreignValueArity)
import Phpurs.Printer (printExpr, safeFuncName, safeName)
import Phpurs.Printer.Context (exactSuffix)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName(..))

type ForeignSignature = { args :: Array ExprType, ret :: ExprType }

-- | Boundary adaptation derived from the foreign import type.
data Conversion
  = ConvertDirect String
  | ConvertAdaptFn Int
  | ConvertEffect Conversion
  | ConvertPromise Conversion
  | ConvertAff Conversion

data Contract
  = PureContract ExprType
  | EffectContract ExprType
  | AffContract ExprType
  | UncurriedContract (Array ExprType) ExprType

data CancelMode
  = NoCancel
  | CancelToken
  | CancelAmp

derive instance eqCancelMode :: Eq CancelMode

data MatchedDecl
  = MatchFunc PhpFuncDecl
  | MatchConst PhpConstDecl
  | MatchMissing
  | MatchDuplicate

conversionFor :: ExprType -> Maybe Conversion
conversionFor ty = case stripForAll ty of
  Any -> Just (ConvertDirect RuntimeNames.value)
  Record _ -> Just (ConvertDirect RuntimeNames.record)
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

conversionCallable :: Conversion -> String
conversionCallable conversion = case conversion of
  ConvertDirect helper -> "'" <> helper <> "'"
  ConvertAdaptFn 0 -> "'" <> RuntimeNames.adaptFn <> "'"
  _ -> "function($__value) { return " <> applyConversion conversion "$__value" <> "; }"

adaptReturn :: ExprType -> String -> String
adaptReturn ty expr = case conversionFor ty of
  Just conversion -> applyConversion conversion expr
  Nothing -> expr

stripForAll :: ExprType -> ExprType
stripForAll (ForAll _ t) = stripForAll t
stripForAll t = t

flattenFuncType :: ExprType -> ForeignSignature
flattenFuncType ty = case stripForAll ty of
  Func args ret ->
    let
      inner = flattenFuncType ret
    in
      { args: args <> inner.args, ret: inner.ret }
  other -> { args: [], ret: other }

classifyContract :: String -> Array ExprType -> ExprType -> Contract
classifyContract modName outerArgs ret = case stripForAll ret of
  ADT _ fqn [ inner ]
    | fqn == [ "Effect", "Effect" ]
        || fqn == Array.snoc (String.split (Pattern ".") modName) "Effect" ->
        EffectContract inner
  ADT _ [ "Effect", "Aff", "Compat", "EffectFnAff" ] [ inner ] -> AffContract inner
  ADT _ [ "Effect", "Uncurried", name ] typeArgs
    | Array.null outerArgs && isUncurriedName "EffectFn" name (Array.length typeArgs) ->
        splitUncurried typeArgs (PureContract ret)
  ADT _ [ "Data", "Function", "Uncurried", name ] typeArgs
    | Array.null outerArgs && isUncurriedName "Fn" name (Array.length typeArgs) ->
        splitUncurried typeArgs (PureContract ret)
  other -> PureContract other

isUncurriedName :: String -> String -> Int -> Boolean
isUncurriedName prefix name typeArgCount =
  typeArgCount >= 1 && name == prefix <> show (typeArgCount - 1)

splitUncurried :: Array ExprType -> Contract -> Contract
splitUncurried typeArgs fallback = case Array.init typeArgs, Array.last typeArgs of
  Just args, Just ret -> UncurriedContract args ret
  _, _ -> fallback

isUnitType :: ExprType -> Boolean
isUnitType ty = case stripForAll ty of
  Unit -> true
  ADT _ [ "Data", "Unit", "Unit" ] [] -> true
  _ -> false

isVoidPhpReturn :: PhpFuncDecl -> Boolean
isVoidPhpReturn fn = String.toLower (String.trim fn.returnType) == "void"

detectCancelMode :: Map String String -> PhpFuncDecl -> CancelMode
detectCancelMode aliases fn = case Array.head fn.params of
  Nothing -> NoCancel
  Just p -> case String.toLower (resolvePhpType aliases p.rawType) of
    "amp\\cancellation" -> CancelAmp
    "phpurscanceltoken" -> CancelToken
    _ -> NoCancel

matchDecl :: ParsedPhpFfi -> String -> MatchedDecl
matchDecl parsed ident =
  let
    exactFuncs = Array.filter (\f -> f.exportName == ident) parsed.functions
    exactConsts = Array.filter (\c -> c.exportName == ident) parsed.consts
    exactCount = Array.length exactFuncs + Array.length exactConsts
  in
    if exactCount > 1 then MatchDuplicate
    else case Array.head exactFuncs, Array.head exactConsts of
      Just f, _ -> MatchFunc f
      _, Just c -> MatchConst c
      Nothing, Nothing ->
        let
          lower = String.toLower ident
          ciFuncs = Array.filter (\f -> String.toLower f.exportName == lower) parsed.functions
          ciConsts = Array.filter (\c -> String.toLower c.exportName == lower) parsed.consts
          ciCount = Array.length ciFuncs + Array.length ciConsts
        in
          if ciCount > 1 then MatchDuplicate
          else case Array.head ciFuncs, Array.head ciConsts of
            Just f, _ -> MatchFunc f
            _, Just c -> MatchConst c
            Nothing, Nothing -> MatchMissing

type IdiomaticBinding =
  { identName :: String
  , modName :: String
  , globalKey :: String
  , funcName :: String
  , ffiNs :: String
  , missingForeign :: String
  , signature :: ForeignSignature
  , contract :: Contract
  , matched :: MatchedDecl
  , cancelMode :: CancelMode
  }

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

validateBinding :: IdiomaticBinding -> Array String
validateBinding b = case b.matched of
  MatchMissing -> []
  MatchDuplicate -> [ b.modName <> "." <> b.identName <> ": duplicate idiomatic PHP FFI export" ]
  MatchConst _ -> case b.contract of
    UncurriedContract _ _ ->
      [ b.modName <> "." <> b.identName <> ": const export cannot implement uncurried function" ]
    _ ->
      if Array.null b.signature.args then []
      else [ b.modName <> "." <> b.identName <> ": const export cannot accept function parameters" ]
  MatchFunc fn ->
    let
      expected = case b.contract of
        UncurriedContract uncArgs _ -> Array.length uncArgs
        _ -> Array.length b.signature.args
      effParams = if b.cancelMode == NoCancel then fn.params else Array.drop 1 fn.params
      minArity = Array.length (Array.filter (\p -> not p.hasDefault && not p.isVariadic) effParams)
      maxArity =
        if Array.any _.isVariadic effParams then Nothing
        else Just (Array.length effParams)
      arityErr =
        if expected < minArity || fromMaybe false (map (expected > _) maxArity) then
          [ b.modName <> "." <> b.identName <> ": expected " <> show expected
              <> " parameters, found "
              <> show (Array.length effParams)
          ]
        else []
    in
      arityErr

callbackArgExpr :: Int -> ExprType -> String
callbackArgExpr i ty =
  let
    v = "$v" <> show i
    flat = flattenFuncType ty
    retIsEffect = case stripForAll flat.ret of
      ADT _ [ "Effect", "Effect" ] [ _ ] -> true
      _ -> false
  in
    if not retIsEffect then v
    else if Array.null flat.args then
      "static function () use (" <> v <> ") { return \\is_callable(" <> v <> ") ? (" <> v
        <> ")() : "
        <> v
        <> "; }"
    else
      "static function (...$__cb_args) use (" <> v <> ") { $__eff = (" <> v
        <> ")(...$__cb_args); return \\is_callable($__eff) ? $__eff() : $__eff; }"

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

buildUseClause :: Int -> String
buildUseClause n =
  if n <= 0 then ""
  else " use (" <> String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (n - 1))) <> ")"

adaptAssign :: ExprType -> String
adaptAssign ty = case conversionFor ty of
  Nothing -> ""
  Just conv -> "  $__ret = " <> applyConversion conv "$__ret" <> ";\n"

adaptAssignInline :: ExprType -> String
adaptAssignInline ty = case conversionFor ty of
  Nothing -> ""
  Just conv -> "$__ret = " <> applyConversion conv "$__ret" <> "; "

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
        let
          target = "\\" <> b.ffiNs <> "\\" <> c.phpName
        in
          getter <> globalSlot <> " = " <> adaptReturn b.signature.ret target <> ";\n"
      MatchFunc fn -> case b.contract of
        PureContract retTy ->
          getter <> globalSlot <> " = "
            <> adaptReturn retTy ("\\" <> b.ffiNs <> "\\" <> fn.phpName <> "()")
            <> ";\n"
        EffectContract innerTy ->
          let
            innerBody =
              if isUnitType innerTy || isVoidPhpReturn fn then
                "\\" <> b.ffiNs <> "\\" <> fn.phpName <>
                  "(); return $GLOBALS['Data_Unit_unit'] ?? null;"
              else
                "$__ret = \\" <> b.ffiNs <> "\\" <> fn.phpName <> "(); "
                  <> adaptAssignInline innerTy
                  <> "return $__ret;"
          in
            getter <> globalSlot <> " = static function () { " <> innerBody <> " };\n"
        AffContract innerTy ->
          getter <> globalSlot <> " = " <> buildAffExpr b fn innerTy <> ";\n"
        UncurriedContract uncArgs uncRet ->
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
            getter <> globalSlot <> " = static function (" <> paramsStr <> ") { " <> bodyStr <>
              " };\n"

genIdiomaticWrapper :: Boolean -> IdiomaticBinding -> String
genIdiomaticWrapper emitExact b =
  let
    arity = Array.length b.signature.args
  in
    if arity <= 0 then genZeroArgValue b
    else
      let
        argsWithTypes = Array.mapWithIndex
          ( \i ty ->
              let
                phpTy = exprTypeToPhpType ty
              in
                (if phpTy == "" || i > 0 then "" else phpTy <> " ") <> "$v" <> show i
                  <> (if i > 0 then " = null" else "")
          )
          b.signature.args
        exactArgsWithTypes = Array.mapWithIndex
          ( \i ty ->
              let
                phpTy = exprTypeToPhpType ty
              in
                (if phpTy == "" || i > 0 then "" else phpTy <> " ") <> "$v" <> show i
          )
          b.signature.args
        callArgsStr = String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (arity - 1)))
        retPhpTy = exprTypeToPhpType b.signature.ret
        retTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy <> "|\\Closure"
        exactRetTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy
        exactFn =
          if emitExact then
            "function " <> b.funcName <> exactSuffix <> "("
              <> String.joinWith ", " exactArgsWithTypes
              <> ")"
              <> exactRetTypeSig
              <> " {\n"
              <> genBodyStmts b
              <> "}\n"
          else ""
        overApp =
          if retPhpTy /= "" then "  return $__ret;\n"
          else "  return " <> show arity
            <> " < $__num ? $__ret(...\\array_slice(\\func_get_args(), "
            <> show arity
            <> ")) : $__ret;\n"
        wrapperCall =
          if emitExact then
            "  $__ret = " <> b.funcName <> exactSuffix <> "(" <> callArgsStr <> ");\n" <> overApp
          else
            genBodyStmts b
      in
        exactFn
          <> "function "
          <> b.funcName
          <> "("
          <> String.joinWith ", " argsWithTypes
          <> ")"
          <> retTypeSig
          <> " {\n"
          <> "  $__num = \\func_num_args();\n"
          <> "  if ($__num < "
          <> show arity
          <> ") {\n"
          <> "    $__fn = "
          <> b.funcName
          <> "(...);\n"
          <> "    return \\"
          <> RuntimeNames.curryFallback
          <> "($__fn, \\func_get_args(), "
          <> show arity
          <> ");\n"
          <> "  }\n"
          <> wrapperCall
          <> "}\n"
          <> "$GLOBALS['"
          <> b.globalKey
          <> "'] = "
          <> b.funcName
          <> "(...);\n"
