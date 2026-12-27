-- | Render top-level PHP declarations and elide object-only by-reference params.
module Phpurs.Printer.Decl
  ( printDecl
  , stripObjectOnlyByRef
  ) where

import Prelude

import Data.Array as Array
import Data.Maybe (Maybe(..), isJust)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpParam)
import Phpurs.PhpAst.Traversal (children, containsClosure)
import Phpurs.Printer.Context (PrinterContext, exactSuffix)
import Phpurs.Printer.DeclExact
  ( exactArgStr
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
import Phpurs.Printer.NonCallable (allReturnsNonCallable, isNonCallablePhpType)
import Phpurs.Printer.Support (printIndentedStmts, printReturnType, resolveContinues)

printPrivateFunction
  :: PrinterContext
  -> String
  -> String
  -> Array PhpParam
  -> String
  -> Array PhpExpr
  -> String
printPrivateFunction ctx identifier name args retType stmts =
  let
    isEffCompanion = isJust (String.stripSuffix (Pattern "__phpurs_eff") identifier)
  in
    if not isEffCompanion && containsClosure stmts && not (Array.any (\a -> a.type_ == "&") args) then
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
        <> printIndentedStmts (printExprWith ctx) stmts
        <> "}\n"

printUncurriedFunction
  :: PrinterContext
  -> String
  -> String
  -> Array PhpParam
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
      <> printIndentedStmts (printExprWith ctx) stmts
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
  -> Array PhpParam
  -> String
  -> Array PhpExpr
  -> String
printNativeFunction ctx identifier name args retType stmts =
  if Set.member (safeName identifier) ctx.localExacts then
    let
      noOverApp = isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts
      globalTarget =
        if Array.length args == 1 && noOverApp then safeFuncName name <> exactSuffix
        else safeFuncName name
    in
      "// " <> identifier <> "\n"
        <> genExactFunction ctx name args retType stmts
        <> "\n"
        <> genExactWrapper noOverApp name args retType
        <> "\n"
        <> "$GLOBALS['"
        <> safeName identifier
        <> "'] = "
        <> globalTarget
        <> "(...);\n"
  else
    "// " <> identifier <> "\n"
      <> genNativeCurry ctx (safeFuncName name) args retType stmts
      <> "\n"
      <> "$GLOBALS['"
      <> safeName identifier
      <> "'] = "
      <> safeFuncName name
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
