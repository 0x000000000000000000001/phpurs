-- | Render declarations, exact wrappers and complete PHP modules.
module Phpurs.Printer.Decl
  ( printDecl
  , printPhpFile
  ) where

import Prelude

import Data.Map (Map)
import Data.Map as Map
import Data.Set (Set)
import Data.Set as Set
import Data.String (joinWith, Pattern(..), indexOf)
import Data.String.CodeUnits as CU
import Data.Maybe (Maybe(..), fromMaybe, isNothing)
import Data.Array (filter, length, mapWithIndex)
import Data.Array as Array
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children)
import Phpurs.RuntimeNames as RuntimeNames
import Phpurs.Printer.Context (PrinterContext, exactSuffix)
import Phpurs.Printer.Expr
  ( genNativeCurry
  , genNativeCurryWithRoot
  , printExprWith
  )
import Phpurs.Printer.Names (safeFuncName, safeName)
import Phpurs.Printer.Support
  ( allReturnsNonCallable
  , containsClosure
  , isNonCallablePhpType
  , printReturnType
  , resolveContinues
  )
import Phpurs.Printer.Runtime as Runtime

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
      <>
        "}"

genExactWrapper
  :: String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
genExactWrapper name args retType stmts =
  let
    argStr = joinWith ", "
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
    n = length args
    nStr = show n
    callArgs = joinWith ", " (map (\a -> "$" <> safeName a.name) args)
    noOverApp = (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
      && not (containsClosure stmts)
    fastPartial =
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
          prev2 =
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
                      <>
                        "; return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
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
        in
          prev1 <> prev2
      else ""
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
    "function " <> safeFuncName name <> "(" <> argStr <> ")" <> printReturnType retType <> " {\n"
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

printDecl :: PrinterContext -> PhpDecl -> String
printDecl ctx decl = resolveContinues $ case decl.expression of
  PhpPrivateFunction name args retType stmts ->
    if containsClosure stmts && not (Array.any (\a -> a.type_ == "&") args) then
      "// " <> decl.identifier <> "\n"
        <> genNativeCurry ctx (safeFuncName name) args retType stmts
        <> "\n"
    else
      let
        statements =
          if Array.null stmts then ""
          else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"
        resultType = exactReturnType retType
      in
        "// " <> decl.identifier <> "\n"
          <> "function "
          <> safeFuncName name
          <> "("
          <> exactArgStr args
          <> ")"
          <> resultType
          <> " {\n"
          <> statements
          <> "}\n"
  PhpUncurriedFunction name args retType stmts ->
    let
      statements =
        if Array.null stmts then ""
        else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"
      resultType =
        if containsClosure stmts then printReturnType retType else exactReturnType retType
    in
      "// " <> decl.identifier <> "\n"
        <> "function "
        <> safeFuncName name
        <> "("
        <> exactArgStr args
        <> ")"
        <> resultType
        <> " {\n"
        <> statements
        <> "}\n"
        <> "$GLOBALS['"
        <> safeName decl.identifier
        <> "'] = "
        <> safeFuncName name
        <> "(...);\n"
  PhpCompactLoop name args retType stmts ->
    "// " <> decl.identifier <> "\n"
      <> genNativeCurryWithRoot true ctx (safeFuncName name) args retType stmts
      <> "\n"
      <> "$GLOBALS['"
      <> safeName decl.identifier
      <> "'] = "
      <> safeFuncName name
      <> "(...);\n"
  PhpNativeFunction name args retType stmts ->
    let
      isExact = Set.member (safeName decl.identifier) ctx.exacts
      directUnaryExact = isExact
        && Array.length args == 1
        && (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
        && not (containsClosure stmts)
      globalTarget =
        if directUnaryExact then safeFuncName name <> exactSuffix
        else safeFuncName name
    in
      "// " <> decl.identifier <> "\n"
        <>
          ( if isExact then
              genExactFunction ctx name args retType stmts
                <> "\n"
                <> genExactWrapper name args retType stmts
            else genNativeCurry ctx (safeFuncName name) args retType stmts
          )
        <> "\n"
        <> "$GLOBALS['"
        <> safeName decl.identifier
        <> "'] = "
        <> globalTarget
        <> "(...);\n"
  PhpGlobalAssign name expr ->
    "// " <> decl.identifier <> "\n$GLOBALS['" <> safeName name <> "'] = " <> printExprWith ctx expr
      <> ";\n"
  expr ->
    "// " <> decl.identifier <> "\n$" <> safeName decl.identifier <> " = " <> printExprWith ctx expr
      <> ";\n"

-- | Elide `&` at print time on `PhpPrivateFunction` parameters when no function
-- | in the module mutates an array element or reassigns a `&` parameter: PHP
-- | objects are handles, so passing them by value avoids per-call IS_REFERENCE
-- | boxing while preserving identical in-place property mutations.
stripObjectOnlyByRef :: Array PhpDecl -> Array PhpDecl
stripObjectOnlyByRef decls =
  if Array.any declNeedsByRef decls then decls
  else map stripDecl decls
  where
  declNeedsByRef d = case d.expression of
    PhpPrivateFunction _ args _ stmts -> bodyNeedsByRef args stmts
    PhpNativeFunction _ args _ stmts -> bodyNeedsByRef args stmts
    PhpUncurriedFunction _ args _ stmts -> bodyNeedsByRef args stmts
    PhpCompactLoop _ args _ stmts -> bodyNeedsByRef args stmts
    _ -> false

  bodyNeedsByRef args stmts =
    let
      refParams = Set.fromFoldable
        (Array.mapMaybe (\a -> if a.type_ == "&" then Just a.name else Nothing) args)
    in
      Array.any (exprNeedsByRef refParams) stmts

  exprNeedsByRef refParams = go
    where
    go = case _ of
      PhpAssignExpr (PhpArrayIndex _ _) _ -> true
      PhpAssign name _ | Set.member name refParams -> true
      other -> Array.any go (children other)

  stripDecl d = case d.expression of
    PhpPrivateFunction name args ret stmts ->
      d
        { expression = PhpPrivateFunction name
            (map (\a -> if a.type_ == "&" then a { type_ = "" } else a) args)
            ret
            stmts
        }
    _ -> d

splitForeignPreamble :: String -> { preamble :: Maybe String, body :: String }
splitForeignPreamble ffiString =
  let
    pLen = CU.length RuntimeNames.ffiPreambleMarker
  in
    if CU.take pLen ffiString /= RuntimeNames.ffiPreambleMarker then
      { preamble: Nothing, body: ffiString }
    else
      let
        rest = CU.drop pLen ffiString
      in
        case indexOf (Pattern RuntimeNames.ffiBodyMarker) rest of
          Nothing -> { preamble: Nothing, body: ffiString }
          Just idx ->
            { preamble: Just (CU.take idx rest)
            , body: CU.drop (idx + CU.length RuntimeNames.ffiBodyMarker) rest
            }

usesRuntimeHelpers :: String -> Boolean
usesRuntimeHelpers text =
  let
    mentions token = not (isNothing (indexOf (Pattern token) text))
  in
    mentions "phpurs_"
      || mentions RuntimeNames.cancelTokenClass
      || mentions "PhpursThenable"
      || mentions "PhpursExport"

isCompactLoop :: PhpDecl -> Boolean
isCompactLoop d = case d.expression of
  PhpCompactLoop _ _ _ _ -> true
  _ -> false

-- | Assemble a complete PHP module: namespace/imports, runtime, FFI, data
-- | declarations and bindings. Bundle mode uses a bracketed namespace.
printPhpFile :: Boolean -> String -> Map String Int -> PhpFile -> String
printPhpFile isBundle ffiString allArities file =
  let
    ns = joinWith "\\" file.namespace
    importsToRequire = filter
      (\i -> let m = joinWith "." i in m /= "Prim" && isNothing (indexOf (Pattern "Prim.") m))
      file.imports
    imps =
      if isBundle then ""
      else joinWith "\n" $ map
        (\i -> "require_once __DIR__ . '/../" <> joinWith "." i <> "/index.php';")
        importsToRequire
    debugImps = "// ALL IMPORTS: " <> joinWith ", " (map (joinWith ".") file.imports)
      <> "\n// TO REQUIRE: "
      <> joinWith ", " (map (joinWith ".") importsToRequire)
      <> "\n"
    compactRuntime =
      if Array.any isCompactLoop file.decls then "interface Phpurs_InternalCallable {}\n"
      else ""
    rawDeclsStr = compactRuntime <> joinWith "\n" file.rawDecls
    ctx = { arities: allArities, exacts: exactBodies allArities file }
    decls = joinWith "\n" $ map (printDecl ctx) (stripObjectOnlyByRef file.decls)
    split = splitForeignPreamble ffiString
    body = split.body <> "\n\n" <> rawDeclsStr <> "\n\n" <> decls
    usesHelpers = usesRuntimeHelpers (ffiString <> "\n" <> body)
    runtimeRequire =
      if isBundle || not usesHelpers then ""
      else "if (!\\function_exists('" <> RuntimeNames.curryFallback <> "') || !\\function_exists('"
        <> RuntimeNames.executeEffect
        <> "') || !\\function_exists('"
        <> RuntimeNames.refNew
        <> "') || !\\function_exists('"
        <> RuntimeNames.value
        <> "') || !\\function_exists('"
        <> RuntimeNames.record
        <> "') || !\\function_exists('"
        <> RuntimeNames.promise
        <> "')) require_once __DIR__ . '/../runtime.php';\n"
    dataPreamble =
      if not (isNothing (indexOf (Pattern "Phpurs_Data") body)) then Runtime.dataClasses else ""
    primUndef = "\n$GLOBALS['" <> safeName "Prim_undefined"
      <> "'] = function() { throw new \\Exception(\"undefined\"); };\n"
  in
    case split.preamble of
      Just ffiPreamble ->
        let
          lead =
            if isBundle then ""
            else
              let
                reqBlock = runtimeRequire <> imps
              in
                "<?php\n\n" <>
                  if reqBlock == "" then "" else "namespace {\n" <> reqBlock <> "\n}\n\n"
        in
          lead <> ffiPreamble <> "\n\nnamespace " <> ns <> " {\n" <> debugImps <> "\n"
            <> dataPreamble
            <> primUndef
            <> body
            <> "\n}\n"
      Nothing ->
        let
          prefix =
            if isBundle then "namespace " <> ns <> " {\n"
            else "<?php\n\nnamespace " <> ns <> ";\n\n"
          suffix = if isBundle then "\n}\n" else "\n"
        in
          prefix <> debugImps <> runtimeRequire <> imps <> "\n\n" <> dataPreamble <> primUndef
            <> body
            <> suffix
