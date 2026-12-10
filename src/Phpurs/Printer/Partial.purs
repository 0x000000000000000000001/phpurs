-- | Shared PHP parameter formatting and n-1 / n-2 partial-application fast
-- | paths used by both curried closures (`Curry`) and exact wrappers (`DeclExact`).
module Phpurs.Printer.Partial
  ( fastPartialBranches
  , formatCurryParam
  , formatParams
  , lastPartialReturn
  , varNames
  ) where

import Prelude

import Data.Array (length, mapWithIndex)
import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.String (joinWith)
import Phpurs.PhpAst (PhpParam)
import Phpurs.Printer.Names (safeName)

formatCurryParam :: Boolean -> Boolean -> Int -> PhpParam -> String
formatCurryParam allowRef withDefault i a =
  let
    t =
      if allowRef && a.type_ == "&" then "&"
      else if a.type_ == "mixed" then ""
      else if a.type_ /= "" && i == 0 then a.type_ <> " "
      else ""
  in
    t <> "$" <> safeName a.name <> (if withDefault && i > 0 then " = null" else "")

formatParams :: Boolean -> Boolean -> Array PhpParam -> String
formatParams allowRef withDefault args =
  joinWith ", " (mapWithIndex (formatCurryParam allowRef withDefault) args)

varNames :: Array PhpParam -> String
varNames args = joinWith ", " (map (\a -> "$" <> safeName a.name) args)

prependCapture :: Maybe String -> String -> String
prependCapture extraCapture vars = case extraCapture of
  Just cap -> cap <> ", " <> vars
  Nothing -> vars

partialReturnStmt :: Boolean -> String -> Int -> String
partialReturnStmt noOverApp callTarget nCheck =
  if noOverApp then "return " <> callTarget <> ";"
  else "$__n = \\func_num_args(); $__r = " <> callTarget
    <> "; return $__n > "
    <> show nCheck
    <> " ? $__r(...\\array_slice(\\func_get_args(), "
    <> show nCheck
    <> ")) : $__r;"

-- | Emit the `return function($last) use (...) { ... };` statement for an
-- | `(n - 1)`-argument partial application.
lastPartialReturn :: Maybe String -> Boolean -> String -> Array PhpParam -> Maybe String
lastPartialReturn extraCapture noOverApp callTarget args = case Array.unsnoc args of
  Just { init, last } | length init >= 1 ->
    let
      lastVar = "$" <> safeName last.name
      useVars = prependCapture extraCapture (varNames init)
    in
      Just
        ( "    return function(" <> lastVar <> ") use (" <> useVars <> ") { "
            <> partialReturnStmt noOverApp callTarget 1
            <> " };\n"
        )
  _ -> Nothing

-- | Emit the `if ($__num === n - 2)` branch for 3- and 4-argument callables.
penultPartialBranch :: Maybe String -> Boolean -> String -> Array PhpParam -> String
penultPartialBranch extraCapture noOverApp callTarget args =
  let
    nArgs = length args
  in
    if nArgs == 3 || nArgs == 4 then
      case Array.unsnoc args of
        Just { init, last } -> case Array.unsnoc init of
          Just { init: init2, last: penult } ->
            let
              init2Vars = varNames init2
              penultVar = "$" <> safeName penult.name
              lastVar = "$" <> safeName last.name
              innerUse = prependCapture extraCapture (init2Vars <> ", " <> penultVar)
              outerUse = prependCapture extraCapture init2Vars
              inner =
                "return function(" <> lastVar <> ") use (" <> innerUse <> ") { "
                  <> partialReturnStmt noOverApp callTarget 1
                  <> " };"
              pBody =
                if noOverApp then
                  "if (\\func_num_args() < 2) { " <> inner <> " } return " <> callTarget <> ";"
                else
                  "$__n = \\func_num_args(); if ($__n < 2) { " <> inner <> " } $__r = "
                    <> callTarget
                    <> "; return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
            in
              "  if ($__num === " <> show (nArgs - 2) <> ") {\n"
                <> "    return function("
                <> penultVar
                <> ", "
                <> lastVar
                <> " = null) use ("
                <> outerUse
                <> ") { "
                <> pBody
                <> " };\n"
                <> "  }\n"
          Nothing -> ""
        Nothing -> ""
    else ""

-- | Emit the `n - 1` and (for 3/4-arg callables) `n - 2` partial-application
-- | fast-path branches keyed on `$__num`.
fastPartialBranches :: Maybe String -> Boolean -> String -> Array PhpParam -> String
fastPartialBranches extraCapture noOverApp callTarget args =
  let
    nArgs = length args
    lastBranch = case lastPartialReturn extraCapture noOverApp callTarget args of
      Just ret -> "  if ($__num === " <> show (nArgs - 1) <> ") {\n" <> ret <> "  }\n"
      Nothing -> ""
  in
    lastBranch <> penultPartialBranch extraCapture noOverApp callTarget args
