-- | Render declarations, exact wrappers and complete PHP modules.
module Phpurs.Printer.Decl
  ( printDecl
  , printPhpFile
  ) where

import Prelude

import Data.Array (filter)
import Data.Array as Array
import Data.Map (Map)
import Data.Maybe (Maybe(..), isNothing)
import Data.Set as Set
import Data.String (Pattern(..), indexOf, joinWith)
import Data.String.CodeUnits as CU
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children)
import Phpurs.Printer.Context (PrinterContext, exactSuffix)
import Phpurs.Printer.DeclExact
  ( exactArgStr
  , exactBodies
  , exactReturnType
  , genExactFunction
  , genExactWrapper
  )
import Phpurs.Printer.Expr
  ( genNativeCurry
  , genNativeCurryWithRoot
  , printExprWith
  )
import Phpurs.Printer.Names (safeFuncName, safeName)
import Phpurs.Printer.Runtime as Runtime
import Phpurs.Printer.Support
  ( allReturnsNonCallable
  , containsClosure
  , isNonCallablePhpType
  , printReturnType
  , resolveContinues
  )
import Phpurs.RuntimeNames as RuntimeNames

printIndentedStmts :: PrinterContext -> Array PhpExpr -> String
printIndentedStmts ctx stmts =
  if Array.null stmts then ""
  else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"

printPrivateFunction
  :: PrinterContext
  -> String
  -> String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
printPrivateFunction ctx identifier name args retType stmts =
  if containsClosure stmts && not (Array.any (\a -> a.type_ == "&") args) then
    "// " <> identifier <> "\n"
      <> genNativeCurry ctx (safeFuncName name) args retType stmts
      <> "\n"
  else
    "// " <> identifier <> "\n"
      <> "function "
      <> safeFuncName name
      <> "("
      <> exactArgStr args
      <> ")"
      <> exactReturnType retType
      <> " {\n"
      <> printIndentedStmts ctx stmts
      <> "}\n"

printUncurriedFunction
  :: PrinterContext
  -> String
  -> String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
printUncurriedFunction ctx identifier name args retType stmts =
  let
    resultType =
      if containsClosure stmts then printReturnType retType else exactReturnType retType
  in
    "// " <> identifier <> "\n"
      <> "function "
      <> safeFuncName name
      <> "("
      <> exactArgStr args
      <> ")"
      <> resultType
      <> " {\n"
      <> printIndentedStmts ctx stmts
      <> "}\n"
      <> "$GLOBALS['"
      <> safeName identifier
      <> "'] = "
      <> safeFuncName name
      <> "(...);\n"

printNativeFunction
  :: PrinterContext
  -> String
  -> String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
printNativeFunction ctx identifier name args retType stmts =
  let
    isExact = Set.member (safeName identifier) ctx.exacts
    directUnaryExact = isExact
      && Array.length args == 1
      && (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
      && not (containsClosure stmts)
    globalTarget =
      if directUnaryExact then safeFuncName name <> exactSuffix
      else safeFuncName name
  in
    "// " <> identifier <> "\n"
      <>
        ( if isExact then
            genExactFunction ctx name args retType stmts
              <> "\n"
              <> genExactWrapper name args retType stmts
          else genNativeCurry ctx (safeFuncName name) args retType stmts
        )
      <> "\n"
      <> "$GLOBALS['"
      <> safeName identifier
      <> "'] = "
      <> globalTarget
      <> "(...);\n"

printDecl :: PrinterContext -> PhpDecl -> String
printDecl ctx decl = resolveContinues $ case decl.expression of
  PhpPrivateFunction name args retType stmts ->
    printPrivateFunction ctx decl.identifier name args retType stmts
  PhpUncurriedFunction name args retType stmts ->
    printUncurriedFunction ctx decl.identifier name args retType stmts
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
    printNativeFunction ctx decl.identifier name args retType stmts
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

buildRuntimeRequire :: Boolean -> Boolean -> String
buildRuntimeRequire isBundle usesHelpers =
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

type FileEnvelope =
  { isBundle :: Boolean
  , ns :: String
  , preamble :: Maybe String
  , debugImps :: String
  , runtimeRequire :: String
  , imps :: String
  , dataPreamble :: String
  , primUndef :: String
  , body :: String
  }

wrapPhpFile :: FileEnvelope -> String
wrapPhpFile env = case env.preamble of
  Just ffiPreamble ->
    let
      lead =
        if env.isBundle then ""
        else
          let
            reqBlock = env.runtimeRequire <> env.imps
          in
            "<?php\n\n" <>
              if reqBlock == "" then "" else "namespace {\n" <> reqBlock <> "\n}\n\n"
    in
      lead <> ffiPreamble <> "\n\nnamespace " <> env.ns <> " {\n" <> env.debugImps <> "\n"
        <> env.dataPreamble
        <> env.primUndef
        <> env.body
        <> "\n}\n"
  Nothing ->
    let
      prefix =
        if env.isBundle then "namespace " <> env.ns <> " {\n"
        else "<?php\n\nnamespace " <> env.ns <> ";\n\n"
      suffix = if env.isBundle then "\n}\n" else "\n"
    in
      prefix <> env.debugImps <> env.runtimeRequire <> env.imps <> "\n\n" <> env.dataPreamble
        <> env.primUndef
        <> env.body
        <> suffix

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
    runtimeRequire = buildRuntimeRequire isBundle usesHelpers
    dataPreamble =
      if not (isNothing (indexOf (Pattern "Phpurs_Data") body)) then Runtime.dataClasses else ""
    primUndef = "\n$GLOBALS['" <> safeName "Prim_undefined"
      <> "'] = function() { throw new \\Exception(\"undefined\"); };\n"
  in
    wrapPhpFile
      { isBundle
      , ns
      , preamble: split.preamble
      , debugImps
      , runtimeRequire
      , imps
      , dataPreamble
      , primUndef
      , body
      }
