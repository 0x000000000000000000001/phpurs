-- | Contract classification, cancellation detection, declaration matching,
-- | callback adaptation, and static validation for idiomatic PHP FFI bindings.
module Phpurs.Foreign.IdiomaticTypes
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
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.Foreign.Conversion (ForeignSignature, flattenFuncType, stripForAll)
import Phpurs.Foreign.PhpScan (ParsedPhpFfi, PhpConstDecl, PhpFuncDecl, resolvePhpType)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.CoreFn (ExprType(..))

-- | Prepared metadata for one PureScript foreign import bound to an idiomatic
-- | PHP FFI file.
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

-- | Calling convention expected by the PureScript foreign import type.
data Contract
  = PureContract ExprType
  | EffectContract ExprType
  | AffContract ExprType
  | UncurriedContract (Array ExprType) ExprType

-- | Cooperative cancellation parameter injected into idiomatic `EffectFnAff`
-- | implementations, when the PHP function declares one as parameter 0.
data CancelMode
  = NoCancel
  | CancelToken
  | CancelAmp

derive instance eqCancelMode :: Eq CancelMode

-- | Result of matching a PureScript foreign identifier against parsed PHP
-- | top-level `function` and `const` declarations.
data MatchedDecl
  = MatchFunc PhpFuncDecl
  | MatchConst PhpConstDecl
  | MatchMissing
  | MatchDuplicate

cancelTokenLower :: String
cancelTokenLower = String.toLower RuntimeNames.cancelTokenClass

-- | Classify a flattened foreign signature into its pure, `Effect`,
-- | `EffectFnAff`, or uncurried `FnN`/`EffectFnN` calling contract.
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

-- | True when a PureScript type denotes `Unit`.
isUnitType :: ExprType -> Boolean
isUnitType ty = case stripForAll ty of
  Unit -> true
  ADT _ [ "Data", "Unit", "Unit" ] [] -> true
  _ -> false

-- | True when a PHP function declaration specifies a `: void` return type.
isVoidPhpReturn :: PhpFuncDecl -> Boolean
isVoidPhpReturn fn = String.toLower (String.trim fn.returnType) == "void"

-- | Detect whether the first PHP parameter requests a cancellation token
-- | (`PhpursCancelToken` or `Amp\Cancellation`), injected automatically by
-- | generated `EffectFnAff` wrappers rather than passed from PureScript.
detectCancelMode :: Map String String -> PhpFuncDecl -> CancelMode
detectCancelMode aliases fn = case Array.head fn.params of
  Nothing -> NoCancel
  Just p ->
    let
      resolved = String.toLower (resolvePhpType aliases p.rawType)
    in
      if resolved == "amp\\cancellation" then CancelAmp
      else if resolved == cancelTokenLower then CancelToken
      else NoCancel

-- | Match a PureScript foreign identifier against parsed PHP declarations,
-- | preferring an exact name match and falling back to case-insensitive lookup.
matchDecl :: ParsedPhpFfi -> String -> MatchedDecl
matchDecl parsed ident = case matchBy (_ == ident) of
  MatchMissing ->
    let
      lower = String.toLower ident
    in
      matchBy (\name -> String.toLower name == lower)
  found -> found
  where
  matchBy pred =
    let
      funcs = Array.filter (pred <<< _.exportName) parsed.functions
      consts = Array.filter (pred <<< _.exportName) parsed.consts
    in
      if Array.length funcs + Array.length consts > 1 then MatchDuplicate
      else case Array.head funcs, Array.head consts of
        Just f, _ -> MatchFunc f
        _, Just c -> MatchConst c
        Nothing, Nothing -> MatchMissing

-- | Adapt argument `i` when passing a PureScript callback returning `Effect`
-- | into idiomatic PHP so invoking the callback executes the returned thunk.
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

-- | Build a PHP `use ($v0, ...)` capture list for `n` wrapper parameters.
buildUseClause :: Int -> String
buildUseClause n =
  if n <= 0 then ""
  else " use (" <> String.joinWith ", " (map (\i -> "$v" <> show i) (Array.range 0 (n - 1))) <> ")"

-- | Validate arity and declaration-kind compatibility for an idiomatic binding.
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
    in
      if expected < minArity || fromMaybe false (map (expected > _) maxArity) then
        [ b.modName <> "." <> b.identName <> ": expected " <> show expected
            <> " parameters, found "
            <> show (Array.length effParams)
        ]
      else []
