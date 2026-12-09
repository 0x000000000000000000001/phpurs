-- | Prepare a module's foreign exports and their public PHP calling wrappers.
module Phpurs.Foreign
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
import Phpurs.Foreign.Idiomatic
  ( conversionFor
  , flattenFuncType
  , genIdiomaticForeign
  )
import Phpurs.Foreign.Legacy (ForeignBinding, genNativeWrapper)
import Phpurs.Foreign.PhpScan (tryParseIdiomaticPhp)
import Phpurs.PhpAst (PhpExpr(..), foreignValueArity)
import Phpurs.Printer (printExpr, safeFuncName, safeName)
import Phpurs.Printer.Context (exactSuffix)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName(..))

type ForeignModule = { arities :: Map String Int, code :: String, errors :: Array String }

-- | Keep arities and wrappers together so both use the same flattened foreign
-- | signature. Source is the original FFI file, including its optional PHP tag.
genForeignModule
  :: { moduleName :: ModuleName, bindings :: Map Ident (Maybe ExprType), source :: String }
  -> ForeignModule
genForeignModule args@{ moduleName: ModuleName name, bindings, source } =
  case if String.trim source /= "" then tryParseIdiomaticPhp source else Nothing of
    Just parsed -> genIdiomaticForeign { moduleName: args.moduleName, bindings, parsed }
    Nothing -> genLegacyForeignModule name bindings source

prepareLegacyBinding
  :: String
  -> String
  -> Maybe String
  -> (String -> Maybe Int)
  -> Tuple Ident (Maybe ExprType)
  -> ForeignBinding
prepareLegacyBinding name phpModName ffiBaseVar declaredArity (Tuple (Ident ident) type_) =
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
    , ffiBaseVar
    , exportKey: printExpr Map.empty (PhpString ident)
    , missingForeign: "throw new \\RuntimeException("
        <> printExpr Map.empty (PhpString ("Missing PHP FFI export: " <> name <> "." <> ident))
        <> ")"
    , signature
    }

legacyArityEntry :: (ForeignBinding -> Boolean) -> ForeignBinding -> Tuple String Int
legacyArityEntry hasExactFor binding =
  Tuple binding.globalKey
    ( if Array.null binding.signature.args then foreignValueArity
      else
        let
          n = Array.length binding.signature.args
        in
          if hasExactFor binding then n else -(n) - 1
    )

genLegacyForeignModule :: String -> Map Ident (Maybe ExprType) -> String -> ForeignModule
genLegacyForeignModule name bindings source =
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
    ffiBaseVar = if hasSource then Just ffiBase else Nothing
    prepared = map (prepareLegacyBinding name phpModName ffiBaseVar declaredArity)
      (Map.toUnfoldable bindings :: Array _)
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
    , arities: Map.fromFoldable (map (legacyArityEntry hasExactFor) prepared)
    , code
    }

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
