-- | Prepare a module's foreign exports and their public PHP calling wrappers.
module Phpurs.GenNativeForeign
  ( ForeignModule
  , genForeignModule
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isNothing)
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Types (exprTypeToPhpType)
import Phpurs.Printer.Context (exactSuffix)
import Phpurs.RuntimeNames as RuntimeNames
import Phpurs.PhpAst (PhpExpr(..), foreignValueArity)
import Phpurs.Printer (printExpr, safeFuncName, safeName)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName(..))

type ForeignModule = { arities :: Map String Int, code :: String, errors :: Array String }

type ForeignSignature = { args :: Array ExprType, ret :: ExprType }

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

-- | Keep arities and wrappers together so both use the same flattened foreign
-- | signature. Source is the original FFI file, including its optional PHP tag.
genForeignModule
  :: { moduleName :: ModuleName, bindings :: Map Ident (Maybe ExprType), source :: String }
  -> ForeignModule
genForeignModule { moduleName: ModuleName name, bindings, source } =
  let
    phpModName = String.replaceAll (Pattern ".") (Replacement "_") name
    ffiBase = "$ffi_" <> phpModName
    ffiCode = String.trim
      ( String.replace (Pattern "<?php\n") (Replacement "")
          (String.replace (Pattern "<?php") (Replacement "") source)
      )
    hasSource = ffiCode /= ""
    sourceExports =
      if hasSource then Array.concatMap exportsOfLine (String.split (Pattern "\n") source)
      else []
    dynamicExports = Array.any (\entry -> String.contains (Pattern "$") entry.key) sourceExports
    declaredArity ident =
      if dynamicExports then Nothing
      else case Array.filter (\entry -> entry.key == ident) sourceExports of
        [ entry ] -> entry.arity
        _ -> Nothing
    prepareBinding (Tuple (Ident ident) type_) =
      let
        fullName = phpModName <> "_" <> ident
        flat = flattenFuncType (fromMaybe Any type_)
        signature = case declaredArity ident of
          Just found
            | found > 0 && found < Array.length flat.args && isNothing (conversionFor flat.ret) ->
                { args: Array.take found flat.args
                , ret: Func (Array.drop found flat.args) flat.ret
                }
          _ -> flat
      in
        { identName: ident
        , globalKey: safeName fullName
        , funcName: safeFuncName fullName
        , ffiBaseVar: if hasSource then Just ffiBase else Nothing
        , exportKey: printExpr Map.empty (PhpString ident)
        , missingForeign: "throw new \\RuntimeException("
            <> printExpr Map.empty (PhpString ("Missing PHP FFI export: " <> name <> "." <> ident))
            <> ")"
        , signature
        }
    prepared = map prepareBinding (Map.toUnfoldable bindings :: Array _)
    allFuncNames = map _.funcName prepared
    hasExactFor binding =
      not (Array.null binding.signature.args)
        && not (Array.elem (binding.funcName <> exactSuffix) allFuncNames)
    mappings = String.joinWith "\n" (map (\b -> genNativeWrapper (hasExactFor b) b) prepared)
    code =
      if hasSource then
        ffiBase <> " = \\call_user_func(function() {\n  $exports = [];\n"
          <> ffiCode
          <> "\n  return $exports;\n});\n"
          <> mappings
          <> "\n"
      else mappings <> (if mappings /= "" then "\n" else "")
  in
    { errors: validate name prepared source
    , arities: Map.fromFoldable
        ( map
            ( \binding -> Tuple binding.globalKey
                ( if Array.null binding.signature.args then foreignValueArity
                  else
                    let
                      n = Array.length binding.signature.args
                    in
                      if hasExactFor binding then n else -(n) - 1
                )
            )
            prepared
        )
    , code
    }

-- | Boundary adaptation derived from the foreign import type. `Any` and
-- | records need a structural conversion because PureScript records are
-- | stdClass values; `Foreign` and `Object` are accepted as plain arrays by
-- | the runtime, so they stay untouched.
data Conversion
  = ConvertDirect String
  | ConvertEffect Conversion
  | ConvertPromise Conversion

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
  _ -> Nothing

applyConversion :: Conversion -> String -> String
applyConversion conversion expr = case conversion of
  ConvertDirect helper -> "\\" <> helper <> "(" <> expr <> ")"
  ConvertEffect inner -> "\\" <> RuntimeNames.effectMap <> "(" <> expr <> ", "
    <> conversionCallable inner
    <> ")"
  ConvertPromise inner -> "\\" <> RuntimeNames.promiseMap <> "(" <> expr <> ", "
    <> conversionCallable inner
    <> ")"

conversionCallable :: Conversion -> String
conversionCallable conversion = case conversion of
  ConvertDirect helper -> "'" <> helper <> "'"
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

-- | Check fragment syntax and statically known arities before emission.
-- | Missing keys are diagnosed only when their generated wrappers are used. Conditional
-- | assignments keep runtime demand-driven semantics and are reported as
-- | dynamic: the key is accepted, arity is not checked.
validate
  :: String
  -> Array ForeignBinding
  -> String
  -> Array String
validate name bindings source =
  if String.trim source == "" then []
  else
    let
      forbidden = Array.concat
        [ if String.contains (Pattern "declare(strict_types=1)") source then
            [ name <> ": FFI fragment must not contain `declare(strict_types=1)`" ]
          else []
        , if String.contains (Pattern "namespace ") source then
            [ name <> ": FFI fragment must not contain `namespace`" ]
          else []
        ]
      exports = Array.concatMap exportsOfLine (String.split (Pattern "\n") source)
      keys = map _.key exports
      expected = map _.identName bindings
      matched = Array.any (\key -> Array.elem key expected) keys
      -- Loop-generated tables (`$exports["mkEffectFn$i"]`) cannot be checked
      -- key by key; the runtime wrapper still reports missing exports.
      dynamic = Array.any (\entry -> String.contains (Pattern "$") entry.key) exports
      arityError binding =
        case Array.find (\entry -> entry.key == binding.identName) exports of
          Just entry
            | not (Array.null binding.signature.args) ->
                case entry.arity of
                  -- Curried PHP FFI functions legitimately declare fewer
                  -- parameters than the flattened PureScript type; only an
                  -- over-arity literal is a certain mismatch.
                  Just found
                    | found > Array.length binding.signature.args ->
                        Just
                          ( name <> "." <> binding.identName <> ": expected "
                              <> show (Array.length binding.signature.args)
                              <> " parameters, found "
                              <> show found
                          )
                  _ -> Nothing
          _ -> Nothing
    in
      if dynamic || not matched then forbidden
      else forbidden <> Array.mapMaybe arityError bindings

type ExportEntry = { key :: String, arity :: Maybe Int }

exportsOfLine :: String -> Array ExportEntry
exportsOfLine line =
  let
    parts = String.split (Pattern "$exports[") line
  in
    if Array.length parts <= 1 then []
    else Array.mapMaybe parsePart (Array.drop 1 parts)
  where
  parsePart part =
    let
      quote = String.take 1 part
    in
      if quote /= "'" && quote /= "\"" then Nothing
      else do
        end <- String.indexOf (Pattern quote) (String.drop 1 part)
        pure { key: String.take end (String.drop 1 part), arity: arityOf part }

arityOf :: String -> Maybe Int
arityOf line
  | String.contains (Pattern "if (") line = Nothing
  | otherwise = case String.indexOf (Pattern "function") line of
      -- The export may alias a variable or a constant; arity is only
      -- checkable when the assignment contains a function literal.
      Nothing -> Nothing
      Just index ->
        let
          rest = String.drop (index + 8) line
        in
          case String.indexOf (Pattern "(") rest of
            Nothing -> Nothing
            Just open ->
              let
                afterOpen = String.drop (open + 1) rest
              in
                case String.indexOf (Pattern ")") afterOpen of
                  Nothing -> Nothing
                  Just close ->
                    let
                      params = String.take close afterOpen
                    in
                      if String.contains (Pattern "...") params then Nothing
                      else Just
                        ( if String.trim params == "" then 0
                          else Array.length (String.split (Pattern ",") params)
                        )

genNativeWrapper :: Boolean -> ForeignBinding -> String
genNativeWrapper
  emitExact
  { globalKey, funcName, ffiBaseVar, exportKey, missingForeign, signature: flat } =
  let
    arity = Array.length flat.args
    globalValue = "$GLOBALS['" <> globalKey <> "']"
    hasExport base = "\\array_key_exists(" <> exportKey <> ", " <> base <> ")"
    exportValue base = base <> "[" <> exportKey <> "]"
    ffiValue = case ffiBaseVar of
      Just base -> "(" <> hasExport base <> " ? " <> exportValue base <> " : (" <> missingForeign <>
        "))"
      Nothing -> "(" <> missingForeign <> ")"
  in
    if arity <= 0 then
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
            <> adaptReturn flat.ret (exportValue base)
            <> ";\n} else {\n  unset("
            <> globalValue
            <> ");\n}\n"
          Nothing -> "unset(" <> globalValue <> ");\n"
    else
      let
        argsWithTypes = Array.mapWithIndex
          ( \i ty ->
              let
                phpTy = exprTypeToPhpType ty
              in
                (if phpTy == "" || i > 0 then "" else phpTy <> " ") <> "$v" <> show i <>
                  (if i > 0 then " = null" else "")
          )
          flat.args
        exactArgsWithTypes = Array.mapWithIndex
          ( \i ty ->
              let
                phpTy = exprTypeToPhpType ty
              in
                (if phpTy == "" || i > 0 then "" else phpTy <> " ") <> "$v" <> show i
          )
          flat.args
        callArgs = map (\i -> "$v" <> show i) (Array.range 0 (arity - 1))
        callArgsStr = String.joinWith ", " callArgs

        retPhpTy = exprTypeToPhpType flat.ret
        retTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy <> "|\\Closure"
        exactRetTypeSig = if retPhpTy == "" then "" else ": " <> retPhpTy

        lookupAndCall = case ffiBaseVar of
          Just name ->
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

        adaptation = case conversionFor flat.ret of
          Nothing -> ""
          Just conversion -> "  $__ret = " <> applyConversion conversion "$__ret" <> ";\n"

        exactFn =
          if emitExact then
            "function " <> funcName <> exactSuffix <> "("
              <> String.joinWith ", " exactArgsWithTypes
              <> ")"
              <> exactRetTypeSig
              <> " {\n"
              <> lookupAndCall
              <> adaptation
              <> "  return $__ret;\n"
              <> "}\n"
          else ""

        partialFastPath =
          if not emitExact || arity < 2 then ""
          else
            let
              lastArg = "$v" <> show (arity - 1)
              capturedLast = String.joinWith ", "
                (map (\i -> "$v" <> show i) (Array.range 0 (arity - 2)))
              exactCall = funcName <> exactSuffix <> "(" <> callArgsStr <> ")"
              retWrap nVar rVar =
                if exprTypeToPhpType flat.ret /= "" then "return " <> rVar <> ";"
                else "return " <> nVar <> " > 1 ? " <> rVar
                  <> "(...\\array_slice(\\func_get_args(), 1)) : "
                  <> rVar
                  <> ";"
              stepLast =
                "  if ($__num === " <> show (arity - 1) <> ") {\n"
                  <> "    return function("
                  <> lastArg
                  <> ") use ("
                  <> capturedLast
                  <> ") { $__n = \\func_num_args(); $__r = "
                  <> exactCall
                  <> "; "
                  <> retWrap "$__n" "$__r"
                  <> " };\n"
                  <> "  }\n"
              stepOneOfThree =
                if arity == 3 then
                  let
                    retWrap2 =
                      if exprTypeToPhpType flat.ret /= "" then "return $__r;"
                      else "return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
                  in
                    "  if ($__num === 1) {\n"
                      <>
                        "    return function($v1, $v2 = null) use ($v0) { $__n = \\func_num_args(); if ($__n < 2) { return function($v2) use ($v0, $v1) { $__n = \\func_num_args(); $__r = "
                      <> exactCall
                      <> "; "
                      <> retWrap "$__n" "$__r"
                      <> " }; } $__r = "
                      <> exactCall
                      <> "; "
                      <> retWrap2
                      <> " };\n"
                      <> "  }\n"
                else ""
            in
              stepLast <> stepOneOfThree

        fallbackStr =
          "  $__num = \\func_num_args();\n"
            <> partialFastPath
            <> "  if ($__num < "
            <> show arity
            <> ") {\n"
            <> "    $__fn = __NAMESPACE__ . '\\\\"
            <> funcName
            <> "';\n"
            <> "    return \\"
            <> RuntimeNames.curryFallback
            <> "($__fn, \\func_get_args(), "
            <> show arity
            <> ");\n"
            <> "  }\n"

        wrapperBody =
          if emitExact then
            "  $__ret = " <> funcName <> exactSuffix <> "(" <> callArgsStr <> ");\n"
              <> genForeignOverApp flat
          else
            lookupAndCall <> genForeignReturn flat
      in
        exactFn
          <> "function "
          <> funcName
          <> "("
          <> String.joinWith ", " argsWithTypes
          <> ")"
          <> retTypeSig
          <> " {\n"
          <> fallbackStr
          <> wrapperBody
          <> "}\n"
          <> "$GLOBALS['"
          <> globalKey
          <> "'] = __NAMESPACE__ . '\\\\"
          <> funcName
          <> "';\n"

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
