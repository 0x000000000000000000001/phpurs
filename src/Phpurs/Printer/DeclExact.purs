-- | Generate exact-arity private PHP bodies and their currying wrappers.
module Phpurs.Printer.DeclExact
  ( exactArgStr
  , exactBodies
  , exactReturnType
  , genExactFunction
  , genExactWrapper
  ) where

import Prelude

import Data.Array (length, mapWithIndex)
import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String (joinWith)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), PhpFile)
import Phpurs.Printer.Context (PrinterContext, exactSuffix)
import Phpurs.Printer.Expr (printExprWith)
import Phpurs.Printer.Names (safeFuncName, safeName)
import Phpurs.Printer.Support
  ( allReturnsNonCallable
  , containsClosure
  , isNonCallablePhpType
  , printReturnType
  )
import Phpurs.RuntimeNames as RuntimeNames

-- | The exact body has the same first-parameter check as the public wrapper,
-- | but requires every argument and returns without the Closure union.
exactArgStr :: Array { name :: String, type_ :: String } -> String
exactArgStr args = joinWith ", "
  ( mapWithIndex
      ( \i a ->
          let
            prefix =
              if a.type_ == "&" then "&"
              else if a.type_ == "mixed" || a.type_ == "" || i > 0 then ""
              else a.type_ <> " "
          in
            prefix <> "$" <> safeName a.name
      )
      args
  )

wrapperArgStr :: Array { name :: String, type_ :: String } -> String
wrapperArgStr args = joinWith ", "
  ( mapWithIndex
      ( \i a ->
          let
            prefix =
              if a.type_ == "&" then "&"
              else if a.type_ == "mixed" || a.type_ == "" || i > 0 then ""
              else a.type_ <> " "
          in
            prefix <> "$" <> safeName a.name <> (if i > 0 then " = null" else "")
      )
      args
  )

exactReturnType :: String -> String
exactReturnType retType =
  if retType == "" || retType == "mixed" || retType == "\\Closure" || retType == "!noncallable" then
    ""
  else ": " <> retType

genExactFunction
  :: PrinterContext
  -> String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
genExactFunction ctx name args retType stmts =
  let
    statements =
      if Array.null stmts then ""
      else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"
    resultType = if containsClosure stmts then printReturnType retType else exactReturnType retType
  in
    "function " <> safeFuncName name <> exactSuffix <> "(" <> exactArgStr args <> ")" <> resultType
      <> " {\n"
      <> statements
      <> "}"

genExactPenultPartial
  :: Array { name :: String, type_ :: String }
  -> String
  -> String
  -> String
  -> String
  -> Boolean
  -> String
genExactPenultPartial args exactCall lastName initUse partialBody noOverApp =
  let
    n = length args
  in
    if n == 3 || n == 4 then
      let
        init2Args = Array.take (n - 2) args
        penultArg = fromMaybe { name: "v_penult", type_: "" } (Array.index args (n - 2))
        penultName = "$" <> safeName penultArg.name
        init2Use = joinWith ", " (map (\a -> "$" <> safeName a.name) init2Args)
        inner1 = "return function(" <> lastName <> ") use (" <> initUse <> ") { "
          <> partialBody
          <> " };"
        body2 =
          if noOverApp then
            "if (\\func_num_args() < 2) { " <> inner1 <> " } return " <> exactCall <> ";"
          else
            "$__n = \\func_num_args(); if ($__n < 2) { " <> inner1 <> " } $__r = "
              <> exactCall
              <> "; return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
      in
        "  if ($__num === " <> show (n - 2) <> ") {\n"
          <> "    return function("
          <> penultName
          <> ", "
          <> lastName
          <> " = null) use ("
          <> init2Use
          <> ") { "
          <> body2
          <> " };\n"
          <> "  }\n"
    else ""

genExactFastPartial
  :: String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Boolean
  -> String
genExactFastPartial name args callArgs noOverApp =
  let
    n = length args
  in
    if n >= 2 && Array.all (\a -> a.type_ /= "&") args then
      let
        exactCall = safeFuncName name <> exactSuffix <> "(" <> callArgs <> ")"
        initArgs = Array.take (n - 1) args
        lastArg = fromMaybe { name: "v_last", type_: "" } (Array.last args)
        lastName = "$" <> safeName lastArg.name
        initUse = joinWith ", " (map (\a -> "$" <> safeName a.name) initArgs)
        partialBody =
          if noOverApp then
            "return " <> exactCall <> ";"
          else
            "$__n = \\func_num_args(); $__r = " <> exactCall
              <> "; return $__n > 1 ? $__r(...\\array_slice(\\func_get_args(), 1)) : $__r;"
        prev1 =
          "  if ($__num === " <> show (n - 1) <> ") {\n"
            <> "    return function("
            <> lastName
            <> ") use ("
            <> initUse
            <> ") { "
            <> partialBody
            <> " };\n"
            <> "  }\n"
      in
        prev1 <> genExactPenultPartial args exactCall lastName initUse partialBody noOverApp
    else ""

genExactWrapper
  :: String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
genExactWrapper name args retType stmts =
  let
    n = length args
    nStr = show n
    callArgs = joinWith ", " (map (\a -> "$" <> safeName a.name) args)
    noOverApp = (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
      && not (containsClosure stmts)
    fastPartial = genExactFastPartial name args callArgs noOverApp
    callAndRet =
      if noOverApp then
        "  return " <> safeFuncName name <> exactSuffix <> "(" <> callArgs <> ");\n"
      else
        "  $__res = " <> safeFuncName name <> exactSuffix <> "(" <> callArgs <> ");\n"
          <> "  return "
          <> nStr
          <> " < $__num ? $__res(...\\array_slice(\\func_get_args(), "
          <> nStr
          <> ")) : $__res;\n"
  in
    "function " <> safeFuncName name <> "(" <> wrapperArgStr args <> ")" <> printReturnType retType
      <> " {\n"
      <> "  $__num = \\func_num_args();\n"
      <> fastPartial
      <> "  if ($__num < "
      <> nStr
      <> ") {\n"
      <> "    $__fn = "
      <> safeFuncName name
      <> "(...);\n"
      <> "    return \\"
      <> RuntimeNames.curryFallback
      <> "($__fn, \\func_get_args(), "
      <> nStr
      <> ");\n"
      <> "  }\n"
      <> callAndRet
      <> "}"

declaredFunctionNames :: PhpFile -> Array String
declaredFunctionNames file = Array.mapMaybe
  ( \decl -> case decl.expression of
      PhpNativeFunction name _ _ _ -> Just (safeFuncName name)
      PhpUncurriedFunction name _ _ _ -> Just (safeFuncName name)
      PhpPrivateFunction name _ _ _ -> Just (safeFuncName name)
      PhpCompactLoop name _ _ _ -> Just (safeFuncName name)
      _ -> Nothing
  )
  file.decls

-- | Every non-colliding native or private function with exact arity gets a
-- | direct exact body; external positive arities in `allArities` also provide
-- | exact bodies emitted by their defining module or FFI wrapper.
exactBodies :: Map String Int -> PhpFile -> Set String
exactBodies allArities file =
  let
    declared = declaredFunctionNames file
    localIds = Set.fromFoldable (map (safeName <<< _.identifier) file.decls)
    candidate decl = case decl.expression of
      PhpNativeFunction name args _ _ -> make decl.identifier name args
      _ -> Nothing
    make identifier name args
      | Array.null args = Nothing
      | Array.any (\a -> a.type_ == "&") args = Nothing
      | Map.lookup (safeName identifier) allArities /= Just (Array.length args) = Nothing
      | Array.elem (safeFuncName name <> exactSuffix) declared = Nothing
      | otherwise = Just (safeName identifier)
    localExacts = Set.fromFoldable (Array.mapMaybe candidate file.decls)
    externalExacts = Set.fromFoldable
      ( Array.mapMaybe
          ( \(Tuple key arity) ->
              if arity > 0 && not (Set.member key localIds) then Just key
              else Nothing
          )
          (Map.toUnfoldable allArities :: Array (Tuple String Int))
      )
  in
    Set.union localExacts externalExacts
