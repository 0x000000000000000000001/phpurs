-- | Render curried PHP closures and partial-application fast paths.
module Phpurs.Printer.Curry
  ( curryBody
  , genCurryWith
  , printCurryStatementsWithEnd
  ) where

import Prelude

import Data.Array (length)
import Data.Array as Array
import Data.Maybe (Maybe(..), isJust)
import Data.String (Pattern(..), joinWith)
import Data.String as String
import Phpurs.PhpAst (PhpExpr(..), PhpParam)
import Phpurs.PhpAst.Traversal (children, containsClosure)
import Phpurs.Printer.Names (safeName)
import Phpurs.Printer.NonCallable (allReturnsNonCallable, isNonCallablePhpType)
import Phpurs.Printer.Partial
  ( fastPartialBranches
  , formatParams
  , lastPartialReturn
  , varNames
  )
import Phpurs.Printer.Support
  ( printCaptures
  , printIndentedStmts
  , printReturnType
  , replaceReturnWithEnd
  )
import Phpurs.RuntimeNames as RuntimeNames

genCurryWith
  :: (PhpExpr -> String)
  -> Array PhpParam
  -> String
  -> Array String
  -> Array PhpExpr
  -> String
genCurryWith render args retType captures stmts =
  let
    useClause = printCaptures captures
    nArgs = length args
  in
    if nArgs == 0 then
      "function()" <> useClause <> printReturnType retType <> " {\n"
        <> (joinWith ";\n" (map render stmts) <> ";")
        <> "\n}"
    else
      let
        argStr = formatParams false true args
        hasNested = containsClosure stmts
        noOverApp = isNonCallablePhpType retType
          || allReturnsNonCallable (map _.name args) stmts
      in
        if nArgs == 1 then
          "function(" <> argStr <> ")" <> useClause <> " {\n"
            <> curryBody render noOverApp stmts
            <> "}"
        else if nArgs == 2 && not hasNested && isSmallNonLoopBody stmts then
          genSmallBinaryClosure render argStr useClause captures noOverApp args stmts
        else
          genMultiArgClosure render argStr useClause noOverApp args stmts

genSmallBinaryClosure
  :: (PhpExpr -> String)
  -> String
  -> String
  -> Array String
  -> Boolean
  -> Array PhpParam
  -> Array PhpExpr
  -> String
genSmallBinaryClosure render argStr useClause captures noOverApp args stmts = case args of
  [ a0, a1 ] ->
    let
      t = if a1.type_ == "mixed" || a1.type_ == "" then "" else a1.type_ <> " "
      a1Arg = t <> "$" <> safeName a1.name
      innerCaptures = printCaptures (captures <> [ a0.name ])
      innerFn =
        "function(" <> a1Arg <> ")" <> innerCaptures <> " {\n"
          <> curryBody render noOverApp stmts
          <> "}"
      body2 =
        if noOverApp then
          "  if (\\func_num_args() < 2) {\n    return " <> innerFn <> ";\n  }\n"
            <> printIndentedStmts render stmts
        else
          let
            curried = printCurryStatementsWithEnd render stmts
          in
            "  $__num = \\func_num_args();\n"
              <> "  if ($__num < 2) {\n    return "
              <> innerFn
              <> ";\n  }\n"
              <> curried.body
              <> (if curried.needsEnd then "  __end:\n" else "")
              <> "  return $__num > 2 ? $__res(...\\array_slice(\\func_get_args(), 2)) : $__res;\n"
    in
      "function(" <> argStr <> ")" <> useClause <> " {\n" <> body2 <> "}"
  _ -> ""

genMultiArgClosure
  :: (PhpExpr -> String)
  -> String
  -> String
  -> Boolean
  -> Array PhpParam
  -> Array PhpExpr
  -> String
genMultiArgClosure render argStr useClause noOverApp args stmts =
  let
    implArgStr = formatParams false false args
    directStmts = printIndentedStmts render stmts
    nStr = show (length args)
    callWithImpl = "$__impl(" <> varNames args <> ")"
    underAppCheck = genUnderAppCheck noOverApp callWithImpl args
    outerBody =
      if noOverApp then
        underAppCheck <> "  return " <> callWithImpl <> ";\n"
      else
        "  $__num = \\func_num_args();\n"
          <> underAppCheck
          <> "  $__res = "
          <> callWithImpl
          <> ";\n"
          <> "  return $__num > "
          <> nStr
          <> " ? $__res(...\\array_slice(\\func_get_args(), "
          <> nStr
          <> ")) : $__res;\n"
  in
    "(function()" <> useClause <> " {\n"
      <> "  $__impl = function("
      <> implArgStr
      <> ")"
      <> useClause
      <> " {\n"
      <> directStmts
      <> "  };\n"
      <> "  return function("
      <> argStr
      <> ") use ($__impl) {\n"
      <> outerBody
      <> "  };\n"
      <> "})()"

genUnderAppCheck :: Boolean -> String -> Array PhpParam -> String
genUnderAppCheck noOverApp callWithImpl args =
  let
    nStr = show (length args)
    implCapture = Just "$__impl"
  in
    case args of
      [ _, _ ] -> case lastPartialReturn implCapture noOverApp callWithImpl args of
        Just p ->
          "  if (" <> (if noOverApp then "\\func_num_args()" else "$__num") <> " < 2) {\n"
            <> p
            <> "  }\n"
        Nothing -> ""
      _ ->
        (if noOverApp then "  $__num = \\func_num_args();\n" else "")
          <> fastPartialBranches implCapture noOverApp callWithImpl args
          <> "  if ($__num < "
          <> nStr
          <> ") {\n"
          <> "    return \\"
          <> RuntimeNames.curryFallback
          <> "($__impl, \\func_get_args(), "
          <> nStr
          <> ");\n"
          <> "  }\n"

isSmallNonLoopBody :: Array PhpExpr -> Boolean
isSmallNonLoopBody stmts = countExprs stmts <= 48 && not (hasLoop stmts)
  where
  countExprs xs = Array.foldl (\acc e -> acc + countOne e) 0 xs
  countOne e = 1 + countExprs (children e)
  hasLoop xs = Array.any check xs
  check = case _ of
    PhpGoto lbl -> isLoopLabel lbl
    PhpLabel lbl -> isLoopLabel lbl
    PhpWhile _ _ -> true
    PhpTryCatch _ _ _ -> true
    PhpContinue -> true
    e -> hasLoop (children e)
  isLoopLabel lbl =
    isJust (String.stripPrefix (Pattern "tco_loop_") lbl)
      || isJust (String.stripPrefix (Pattern "tco_pure_") lbl)

-- | Render the body of a unary callable: either direct statements when the
-- | result is provably non-callable, or with an over-application check.
-- | Both branches evaluate statement rendering lazily inside `if noOverApp` to
-- | preserve linear O(N) printing of nested closures.
curryBody :: (PhpExpr -> String) -> Boolean -> Array PhpExpr -> String
curryBody render noOverApp stmts =
  if noOverApp then
    printIndentedStmts render stmts
  else
    let
      curried = printCurryStatementsWithEnd render stmts
    in
      "  $__num = \\func_num_args();\n"
        <> curried.body
        <> (if curried.needsEnd then "  __end:\n" else "")
        <> "  return $__num > 1 ? $__res(...\\array_slice(\\func_get_args(), 1)) : $__res;\n"

-- | Returns converge before the shared overapplication check. Rewriting stays
-- | inside the current function; nested callable bodies keep their own returns.
printCurryStatementsWithEnd
  :: (PhpExpr -> String) -> Array PhpExpr -> { body :: String, needsEnd :: Boolean }
printCurryStatementsWithEnd render stmts =
  let
    { stmts: rewritten, needsEnd } = replaceReturnWithEnd stmts
  in
    { body: printIndentedStmts render rewritten, needsEnd }
