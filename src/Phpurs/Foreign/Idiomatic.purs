-- | Idiomatic PHP FFI bridge: maps ordinary PHP `function` / `const` files
-- | directly onto PureScript pure, `Effect`, `EffectFnAff`, and callback contracts.
module Phpurs.Foreign.Idiomatic
  ( genIdiomaticForeign
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe, fromMaybe)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.Foreign.Conversion
  ( ForeignModule
  , adaptAssign
  , adaptAssignInline
  , adaptReturn
  , arityEntry
  , conversionCallable
  , conversionFor
  , exactWrapperNames
  , flattenFuncType
  , missingForeignExpr
  )
import Phpurs.Foreign.IdiomaticTypes
  ( CancelMode(..)
  , Contract(..)
  , IdiomaticBinding
  , MatchedDecl(..)
  , buildUseClause
  , callbackArgExpr
  , classifyContract
  , detectCancelMode
  , isUnitType
  , isVoidPhpReturn
  , matchDecl
  , validateBinding
  )
import Phpurs.Foreign.PhpScan (ParsedPhpFfi, PhpFuncDecl)
import Phpurs.Foreign.Wrapper
  ( genPublicWrapper
  , genZeroArgGetter
  , globalSlotExpr
  , wrapperParts
  )
import Phpurs.PhpAst.Names (safeFuncName, safeName)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName(..))

-- | Emit the namespaced FFI body preamble, public wrappers, arity table, and
-- | static validation errors for an idiomatic PHP FFI module.
genIdiomaticForeign
  :: { moduleName :: ModuleName
     , bindings :: Map Ident (Maybe ExprType)
     , parsed :: ParsedPhpFfi
     }
  -> ForeignModule
genIdiomaticForeign { moduleName: ModuleName name, bindings, parsed } =
  let
    phpModName = String.replaceAll (Pattern ".") (Replacement "_") name
    ffiNs = String.replaceAll (Pattern ".") (Replacement "\\") name <> "\\Ffi"
    prepared = map (prepareOne name phpModName ffiNs parsed) (Map.toUnfoldable bindings :: Array _)
    exactNames = exactWrapperNames prepared
    errors = Array.concatMap validateBinding prepared
    preamble = "namespace " <> ffiNs <> " {\n" <> parsed.body <> "\n}"
    wrappers = String.joinWith "\n"
      (map (\b -> genIdiomaticWrapper (Set.member b.funcName exactNames) b) prepared)
    code = RuntimeNames.ffiPreambleMarker <> preamble <> RuntimeNames.ffiBodyMarker <> wrappers <>
      "\n"
    arities = Map.fromFoldable (map (arityEntry exactNames) prepared)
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
    , missingForeign: missingForeignExpr modName ident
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

-- | Emit the inline closure body for a PHP call: unit/`void` contracts return
-- | `Data.Unit.unit`, while value contracts optionally adapt `$__ret` inline
-- | (omitted when `phpurs_aff` performs the mapping via its callable argument).
genInlineCallBody :: Boolean -> PhpFuncDecl -> ExprType -> String -> String
genInlineCallBody adaptInline fn retTy callExpr =
  if isUnitType retTy || isVoidPhpReturn fn then
    callExpr <> "; return $GLOBALS['Data_Unit_unit'] ?? null;"
  else if adaptInline then
    "$__ret = " <> callExpr <> "; " <> adaptAssignInline retTy <> "return $__ret;"
  else
    "return " <> callExpr <> ";"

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
        innerBody = genInlineCallBody true fn innerTy (buildCallExpr b fn [])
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
    mapArg = fromMaybe "null" (map conversionCallable (conversionFor innerTy))
    tokenParam = "\\" <> RuntimeNames.cancelTokenClass <> " $__ct"
    { paramSig, prefix, wantsToken } = case b.cancelMode of
      CancelAmp -> { paramSig: tokenParam, prefix: [ "$__ct->toAmp()" ], wantsToken: "true" }
      CancelToken -> { paramSig: tokenParam, prefix: [ "$__ct" ], wantsToken: "true" }
      NoCancel -> { paramSig: "", prefix: [], wantsToken: "false" }
    body = genInlineCallBody false fn innerTy (buildCallExpr b fn prefix)
  in
    "\\" <> RuntimeNames.aff <> "(static function (" <> paramSig <> ")" <> useClause
      <> " { "
      <> body
      <> " }, "
      <> mapArg
      <> ", "
      <> wantsToken
      <> ")"

genZeroArgEffect :: IdiomaticBinding -> PhpFuncDecl -> ExprType -> String
genZeroArgEffect b fn innerTy =
  "static function () { "
    <> genInlineCallBody true fn innerTy ("\\" <> b.ffiNs <> "\\" <> fn.phpName <> "()")
    <> " }"

genZeroArgUncurried :: IdiomaticBinding -> PhpFuncDecl -> Array ExprType -> ExprType -> String
genZeroArgUncurried b fn uncArgs uncRet =
  let
    k = Array.length uncArgs
    paramsStr = String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (k - 1)))
    callArgs = String.joinWith ", " (Array.mapWithIndex callbackArgExpr uncArgs)
    callExpr = "\\" <> b.ffiNs <> "\\" <> fn.phpName <> "(" <> callArgs <> ")"
  in
    "static function (" <> paramsStr <> ") { "
      <> genInlineCallBody true fn uncRet callExpr
      <> " }"

genZeroArgValue :: IdiomaticBinding -> String
genZeroArgValue b =
  let
    globalSlot = globalSlotExpr b.globalKey
    getter = genZeroArgGetter b.funcName b.globalKey b.missingForeign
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

genIdiomaticWrapper :: Boolean -> IdiomaticBinding -> String
genIdiomaticWrapper emitExact b =
  if Array.null b.signature.args then genZeroArgValue b
  else
    let
      parts = wrapperParts b.signature
      body = genBodyStmts b
    in
      genPublicWrapper
        { funcName: b.funcName
        , globalKey: b.globalKey
        , parts
        , emitExact
        , exactBody: body
        , partialFastPath: ""
        , inlineBody: body
        }
