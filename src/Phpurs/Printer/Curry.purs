-- | Render curried PHP closures and partial-application fast paths.
module Phpurs.Printer.Curry
  ( PhpParam
  , curryBody
  , formatCurryParam
  , genCurryWith
  , printCurryStatements
  , printCurryStatementsWithEnd
  , printDirectStatements
  ) where

import Prelude

import Data.Array (length, mapWithIndex)
import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.String (joinWith, take)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
import Phpurs.Printer.Names (safeName)
import Phpurs.Printer.Support
  ( allReturnsNonCallable
  , containsClosure
  , isNonCallablePhpType
  , printCaptures
  , printReturnType
  , replaceReturnWithEnd
  )
import Phpurs.RuntimeNames as RuntimeNames

type PhpParam = { name :: String, type_ :: String }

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
        argStr = joinWith ", " (mapWithIndex (formatCurryParam false true) args)
        hasNested = containsClosure stmts
        noOverApp = isNonCallablePhpType retType
          || allReturnsNonCallable (map _.name args) stmts
      in
        if nArgs == 1 then
          "function(" <> argStr <> ")" <> useClause <> " {\n"
            <> curryBody render noOverApp 1 stmts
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
          <> curryBody render noOverApp 1 stmts
          <> "}"
      body2 =
        if noOverApp then
          "  if (\\func_num_args() < 2) {\n    return " <> innerFn <> ";\n  }\n"
            <> printDirectStatements render stmts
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
    implArgStr = joinWith ", " (mapWithIndex (formatCurryParam false false) args)
    callArgStr = joinWith ", " (map (\a -> "$" <> safeName a.name) args)
    directStmts = printDirectStatements render stmts
    nStr = show (length args)
    callWithImpl = "$__impl(" <> callArgStr <> ")"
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

genRetImpl :: Boolean -> String -> Int -> String
genRetImpl noOverApp callWithImpl nCheck =
  if noOverApp then "return " <> callWithImpl <> ";"
  else "$__n = \\func_num_args(); $__r = " <> callWithImpl
    <> "; return $__n > "
    <> show nCheck
    <> " ? $__r(...\\array_slice(\\func_get_args(), "
    <> show nCheck
    <> ")) : $__r;"

genFastLastPartial :: Boolean -> String -> Array PhpParam -> Maybe String
genFastLastPartial noOverApp callWithImpl args = case Array.unsnoc args of
  Just { init, last } | Array.length init >= 1 ->
    let
      lastVar = "$" <> safeName last.name
      initVars = joinWith ", " (map (\a -> "$" <> safeName a.name) init)
    in
      Just
        ( "    return function(" <> lastVar <> ") use ($__impl, " <> initVars <> ") { "
            <> genRetImpl noOverApp callWithImpl 1
            <> " };\n"
        )
  _ -> Nothing

genPenultBranch :: Boolean -> String -> Array PhpParam -> String
genPenultBranch noOverApp callWithImpl args =
  let
    nArgs = length args
  in
    if nArgs == 3 || nArgs == 4 then
      case Array.unsnoc args of
        Just { init, last } -> case Array.unsnoc init of
          Just { init: init2, last: penult } ->
            let
              init2Vars = joinWith ", " (map (\a -> "$" <> safeName a.name) init2)
              penultVar = "$" <> safeName penult.name
              lastVar = "$" <> safeName last.name
              initVars = init2Vars <> ", " <> penultVar
              inner =
                "return function(" <> lastVar <> ") use ($__impl, " <> initVars <> ") { "
                  <> genRetImpl noOverApp callWithImpl 1
                  <> " };"
              pBody =
                if noOverApp then
                  "if (\\func_num_args() < 2) { " <> inner <> " } return " <> callWithImpl <> ";"
                else
                  "$__n = \\func_num_args(); if ($__n < 2) { " <> inner <> " } $__r = "
                    <> callWithImpl
                    <> "; return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
              p =
                "    return function(" <> penultVar <> ", " <> lastVar
                  <> " = null) use ($__impl, "
                  <> init2Vars
                  <> ") { "
                  <> pBody
                  <> " };\n"
            in
              "  if ($__num === " <> show (nArgs - 2) <> ") {\n" <> p <> "  }\n"
          Nothing -> ""
        Nothing -> ""
    else ""

genUnderAppCheck :: Boolean -> String -> Array PhpParam -> String
genUnderAppCheck noOverApp callWithImpl args =
  let
    nArgs = length args
    nStr = show nArgs
    fastLast = genFastLastPartial noOverApp callWithImpl args
  in
    case args of
      [ _, _ ] -> case fastLast of
        Just p ->
          "  if (" <> (if noOverApp then "\\func_num_args()" else "$__num") <> " < 2) {\n"
            <> p
            <> "  }\n"
        Nothing -> ""
      _ ->
        let
          lastBranch = case fastLast of
            Just p -> "  if ($__num === " <> show (nArgs - 1) <> ") {\n" <> p <> "  }\n"
            Nothing -> ""
        in
          (if noOverApp then "  $__num = \\func_num_args();\n" else "")
            <> lastBranch
            <> genPenultBranch noOverApp callWithImpl args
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
    let
      p = take 9 lbl
    in
      p == "tco_loop_" || p == "tco_pure_"

curryBody :: (PhpExpr -> String) -> Boolean -> Int -> Array PhpExpr -> String
curryBody render noOverApp nArgs stmts =
  let
    nStr = show nArgs
    underAppBody =
      "    return \\"
        <> RuntimeNames.curryFallback
        <> "($__fn, \\func_get_args(), "
        <> nStr
        <> ");\n"
  in
    if noOverApp then
      ( if nArgs == 1 then ""
        else
          "  if (\\func_num_args() < " <> nStr <> ") {\n"
            <> underAppBody
            <> "  }\n"
      )
        <> printDirectStatements render stmts
    else
      let
        curried = printCurryStatementsWithEnd render stmts
      in
        "  $__num = \\func_num_args();\n"
          <>
            ( if nArgs == 1 then ""
              else
                "  if ($__num < " <> nStr <> ") {\n"
                  <> underAppBody
                  <> "  }\n"
            )
          <> curried.body
          <> (if curried.needsEnd then "  __end:\n" else "")
          <> "  return $__num > "
          <> nStr
          <> " ? $__res(...\\array_slice(\\func_get_args(), "
          <> nStr
          <> ")) : $__res;\n"

printDirectStatements :: (PhpExpr -> String) -> Array PhpExpr -> String
printDirectStatements render stmts =
  if Array.null stmts then ""
  else "  " <> joinWith ";\n  " (map render stmts) <> ";\n"

-- | Returns converge before the shared overapplication check. Rewriting stays
-- | inside the current function; nested callable bodies keep their own returns.
printCurryStatements :: (PhpExpr -> String) -> Array PhpExpr -> String
printCurryStatements render stmts = (printCurryStatementsWithEnd render stmts).body

printCurryStatementsWithEnd
  :: (PhpExpr -> String) -> Array PhpExpr -> { body :: String, needsEnd :: Boolean }
printCurryStatementsWithEnd render stmts =
  let
    { stmts: rewritten, needsEnd } = replaceReturnWithEnd stmts
    body =
      if Array.null rewritten then ""
      else "  " <> joinWith ";\n  " (map render rewritten) <> ";\n"
  in
    { body, needsEnd }
