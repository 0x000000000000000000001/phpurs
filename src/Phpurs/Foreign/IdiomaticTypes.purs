-- | Type adaptation, contract classification and declaration matching for
-- | idiomatic PHP FFI bindings.
module Phpurs.Foreign.IdiomaticTypes
  ( CancelMode(..)
  , Contract(..)
  , Conversion(..)
  , ForeignSignature
  , IdiomaticBinding
  , MatchedDecl(..)
  , adaptAssign
  , adaptAssignInline
  , adaptReturn
  , applyConversion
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
  , stripForAll
  , validateBinding
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.CodeGen.Types (exprTypeToPhpType)
import Phpurs.Foreign.PhpScan (ParsedPhpFfi, PhpConstDecl, PhpFuncDecl, resolvePhpType)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.CoreFn (ExprType(..))

type ForeignSignature = { args :: Array ExprType, ret :: ExprType }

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

formatIdiomaticParam :: Boolean -> Int -> ExprType -> String
formatIdiomaticParam withDefault i ty =
  let
    phpTy = exprTypeToPhpType ty
  in
    (if phpTy == "" || i > 0 then "" else phpTy <> " ") <> "$v" <> show i
      <> (if withDefault && i > 0 then " = null" else "")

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
