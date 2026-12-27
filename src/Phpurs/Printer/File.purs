-- | Assemble complete PHP module files: namespace envelope, imports, runtime
-- | require, FFI preamble/body, data classes and rendered declarations.
module Phpurs.Printer.File
  ( isModuleReferenced
  , printPhpFile
  , stripRequireHeader
  ) where

import Prelude

import Data.Array (filter)
import Data.Array as Array
import Data.Map (Map)
import Data.Maybe (Maybe(..), isJust, isNothing, maybe)
import Data.String (Pattern(..), indexOf, joinWith, split, stripPrefix)
import Data.String.CodeUnits as CU
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.Printer.Decl (printDecl, stripObjectOnlyByRef)
import Phpurs.Printer.DeclExact (localExactInfo)
import Phpurs.Printer.Names (safeName)
import Phpurs.Printer.Runtime as Runtime
import Phpurs.RuntimeNames as RuntimeNames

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
      || mentions RuntimeNames.thenableClass
      || mentions RuntimeNames.exportAttrClass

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
    <> RuntimeNames.intDiv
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

-- | True when a module (identified by its dotted-path segments) is referenced
-- | in emitted PHP code via namespace path, global slot prefix, or escaped class string.
isModuleReferenced :: Array String -> String -> Boolean
isModuleReferenced segs text =
  let
    nsPat = joinWith "\\" segs <> "\\"
    globalPat = joinWith "_" segs <> "_"
    escapedNsPat = joinWith "\\\\" segs <> "\\\\"
  in
    not (isNothing (indexOf (Pattern nsPat) text))
      || not (isNothing (indexOf (Pattern globalPat) text))
      || not (isNothing (indexOf (Pattern escapedNsPat) text))

-- | Strip leading module envelope/import header lines so module reference
-- | scanning inspects only emitted PHP declarations and FFI code.
stripRequireHeader :: String -> String
stripRequireHeader code =
  joinWith "\n" $ filter (not <<< isHeaderLine) (split (Pattern "\n") code)
  where
  isHeaderLine line =
    isJust (stripPrefix (Pattern "require_once ") line)
      || isJust (stripPrefix (Pattern "// ALL IMPORTS:") line)
      || isJust (stripPrefix (Pattern "// TO REQUIRE:") line)
      || isJust (stripPrefix (Pattern "namespace ") line)

-- | Assemble a complete PHP module: namespace/imports, runtime, FFI, data
-- | declarations and bindings. Bundle mode uses a bracketed namespace.
printPhpFile :: Boolean -> String -> Map String Int -> PhpFile -> String
printPhpFile isBundle ffiString allArities file =
  let
    ns = joinWith "\\" file.namespace
    compactRuntime =
      if Array.any isCompactLoop file.decls then
        "interface " <> RuntimeNames.internalCallableInterface <> " {}\n"
      else ""
    rawDeclsStr = compactRuntime <> joinWith "\n" file.rawDecls
    exactInfo = localExactInfo allArities file
    ctx =
      { arities: allArities
      , localExacts: exactInfo.localExacts
      , nonExactLocals: exactInfo.nonExactLocals
      , allowExternalExacts: true
      }
    decls = joinWith "\n" $ map (printDecl ctx) (stripObjectOnlyByRef file.decls)
    splitFfi = splitForeignPreamble ffiString
    body = splitFfi.body <> "\n\n" <> rawDeclsStr <> "\n\n" <> decls
    refText = maybe "" (_ <> "\n") splitFfi.preamble <> body
    importsToRequire = Array.nub $ filter
      ( \i ->
          let
            m = joinWith "." i
          in
            i /= file.namespace
              && m /= "Prim"
              && isNothing (indexOf (Pattern "Prim.") m)
              && isModuleReferenced i refText
      )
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
    usesHelpers = usesRuntimeHelpers body || maybe false usesRuntimeHelpers splitFfi.preamble
    runtimeRequire = buildRuntimeRequire isBundle usesHelpers
    dataPreamble =
      if not (isNothing (indexOf (Pattern RuntimeNames.dataClassPrefix) body)) then
        Runtime.dataClasses
      else ""
    primUndef = "\n$GLOBALS['" <> safeName "Prim_undefined"
      <> "'] = function() { throw new \\Exception(\"undefined\"); };\n"
  in
    wrapPhpFile
      { isBundle
      , ns
      , preamble: splitFfi.preamble
      , debugImps
      , runtimeRequire
      , imps
      , dataPreamble
      , primUndef
      , body
      }
