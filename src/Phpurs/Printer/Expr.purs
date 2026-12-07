-- | Render PHP expressions, calls and currying forms.
module Phpurs.Printer.Expr
  ( genCurry
  , genNativeCurry
  , genNativeCurryWithRoot
  , printExpr
  , printExprWith
  ) where

import Prelude

import Data.Map (Map)
import Data.String (joinWith, replaceAll, take, Pattern(..), Replacement(..))
import Data.Maybe (Maybe(..))
import Data.Array (length, mapWithIndex)
import Data.Array as Array
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
import Phpurs.RuntimeNames as RuntimeNames
import Phpurs.Printer.Context (PrinterContext, emptyContext)
import Phpurs.Printer.Names (printGlobal, safeName)
import Phpurs.Printer.Support
  ( allReturnsNonCallable
  , containsClosure
  , extractSwitch
  , isNonCallablePhpType
  , printCall
  , printCaptures
  , printReturnType
  , replaceReturn
  )

foreign import showInt32Impl :: Int -> String

foreign import escapePhpStringImpl :: String -> String

genNativeCurry
  :: PrinterContext
  -> String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
genNativeCurry = genNativeCurryWithRoot false

genNativeCurryWithRoot
  :: Boolean
  -> PrinterContext
  -> String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
genNativeCurryWithRoot compactRoot ctx name args retType stmts =
  let
    argStr = joinWith ", "
      ( mapWithIndex
          ( \i a ->
              let
                t =
                  if a.type_ == "&" then "&"
                  else if a.type_ == "mixed" then ""
                  else if a.type_ /= "" && i == 0 then a.type_ <> " "
                  else ""
              in
                t <> "$" <> safeName a.name <> (if i > 0 then " = null" else "")
          )
          args
      )
    retStr = printReturnType retType

    nStr = show (length args)

    noOverApp = not compactRoot
      && (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
      && not (containsClosure stmts)
    directStmts =
      if Array.null stmts then ""
      else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"

    fnBody =
      "  $__num = \\func_num_args();\n"
        <> "  if ($__num < "
        <> nStr
        <> ") {\n"
        <> "    $__fn = "
        <> name
        <> "(...);\n"
        <> "    return \\"
        <> RuntimeNames.curryFallback
        <> "($__fn, \\func_get_args(), "
        <> nStr
        <> ");\n"
        <> "  }\n"
        <>
          ( if noOverApp then directStmts
            else
              printCurryStatements ctx stmts
                <> "  __end:\n"
                <>
                  ( if compactRoot then
                      "  if ($__res instanceof Phpurs_InternalCallable) { $__res = \\Closure::fromCallable($__res); }\n"
                    else ""
                  )
                <> "  return "
                <> nStr
                <> " < $__num ? $__res(...\\array_slice(\\func_get_args(), "
                <> nStr
                <> ")) : $__res;\n"
          )

  in
    "function " <> name <> "(" <> argStr <> ")" <> retStr <> " {\n" <> fnBody <> "}"

genCurry
  :: Map String Int
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array String
  -> Array PhpExpr
  -> String
genCurry allArities = genCurryWith (emptyContext allArities)

genCurryWith
  :: PrinterContext
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array String
  -> Array PhpExpr
  -> String
genCurryWith ctx args retType captures stmts =
  let
    useClause = printCaptures captures
  in
    if length args == 0 then
      "function()" <> useClause <> printReturnType retType <> " {\n"
        <> (joinWith ";\n" (map (printExprWith ctx) stmts) <> ";")
        <> "\n}"
    else
      let
        argStr = joinWith ", "
          ( mapWithIndex
              ( \i a ->
                  let
                    t =
                      if a.type_ == "mixed" then ""
                      else if a.type_ /= "" && i == 0 then a.type_ <> " "
                      else ""
                  in
                    t <> "$" <> safeName a.name <> (if i > 0 then " = null" else "")
              )
              args
          )
        nArgs = length args
        noOverApp = (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
          && not (containsClosure stmts)
        smallInline2 = nArgs == 2 && isSmallNonLoopBody stmts
      in
        if nArgs == 1 then
          "function(" <> argStr <> ")" <> useClause <> " {\n"
            <> curryBody ctx noOverApp 1 stmts
            <> "}"
        else if smallInline2 then
          case args of
            [ a0, a1 ] ->
              let
                a0Name = safeName a0.name
                a1Arg =
                  let
                    t =
                      if a1.type_ == "mixed" || a1.type_ == "" then ""
                      else a1.type_ <> " "
                  in
                    t <> "$" <> safeName a1.name
                innerCaptures = printCaptures (captures <> [ a0.name ])
                innerFn =
                  "function(" <> a1Arg <> ")" <> innerCaptures <> " {\n"
                    <> curryBody ctx noOverApp 1 stmts
                    <> "}"
                directStmts =
                  if Array.null stmts then ""
                  else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"
                body2 =
                  if noOverApp then
                    "  if (\\func_num_args() < 2) {\n    return " <> innerFn <> ";\n  }\n"
                      <> directStmts
                  else
                    "  $__num = \\func_num_args();\n"
                      <> "  if ($__num < 2) {\n    return "
                      <> innerFn
                      <> ";\n  }\n"
                      <> printCurryStatements ctx stmts
                      <> "  __end:\n"
                      <>
                        "  return $__num > 2 ? $__res(...\\array_slice(\\func_get_args(), 2)) : $__res;\n"
                _ = a0Name
              in
                "function(" <> argStr <> ")" <> useClause <> " {\n" <> body2 <> "}"
            _ -> ""
        else
          let
            implArgStr = joinWith ", "
              ( mapWithIndex
                  ( \i a ->
                      let
                        t =
                          if a.type_ == "mixed" then ""
                          else if a.type_ /= "" && i == 0 then a.type_ <> " "
                          else ""
                      in
                        t <> "$" <> safeName a.name
                  )
                  args
              )
            callArgStr = joinWith ", " (map (\a -> "$" <> safeName a.name) args)
            directStmts =
              if Array.null stmts then ""
              else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"
            nStr = show nArgs
            callWithImpl = "$__impl(" <> callArgStr <> ")"
            retImpl nCheck =
              if noOverApp then "return " <> callWithImpl <> ";"
              else "$__n = \\func_num_args(); $__r = " <> callWithImpl
                <> "; return $__n > "
                <> show nCheck
                <> " ? $__r(...\\array_slice(\\func_get_args(), "
                <> show nCheck
                <> ")) : $__r;"
            fastLastPartial = case Array.unsnoc args of
              Just { init, last } | Array.length init >= 1 ->
                let
                  lastVar = "$" <> safeName last.name
                  initVars = joinWith ", " (map (\a -> "$" <> safeName a.name) init)
                in
                  Just
                    ( "    return function(" <> lastVar <> ") use ($__impl, " <> initVars <> ") { "
                        <> retImpl 1
                        <> " };\n"
                    )
              _ -> Nothing
            underAppCheck = case args of
              [ _, _ ] -> case fastLastPartial of
                Just p ->
                  "  if (" <> (if noOverApp then "\\func_num_args()" else "$__num") <> " < 2) {\n"
                    <> p
                    <> "  }\n"
                Nothing -> ""
              [ a0, a1, a2 ] ->
                let
                  a0Var = "$" <> safeName a0.name
                  a1Var = "$" <> safeName a1.name
                  a2Var = "$" <> safeName a2.name
                  p2 =
                    "    return function(" <> a2Var <> ") use ($__impl, " <> a0Var <> ", " <> a1Var
                      <> ") { "
                      <> retImpl 1
                      <> " };\n"
                  p1Inner =
                    "return function(" <> a2Var <> ") use ($__impl, " <> a0Var <> ", " <> a1Var
                      <> ") { "
                      <> retImpl 1
                      <> " };"
                  p1Body =
                    if noOverApp then
                      "if (\\func_num_args() < 2) { " <> p1Inner <> " } return " <> callWithImpl <>
                        ";"
                    else
                      "$__n = \\func_num_args(); if ($__n < 2) { " <> p1Inner <> " } $__r = "
                        <> callWithImpl
                        <>
                          "; return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
                  p1 =
                    "    return function(" <> a1Var <> ", " <> a2Var <> " = null) use ($__impl, "
                      <> a0Var
                      <> ") { "
                      <> p1Body
                      <> " };\n"
                  numVar = if noOverApp then "$__num" else "$__num"
                in
                  (if noOverApp then "  $__num = \\func_num_args();\n" else "")
                    <> "  if ("
                    <> numVar
                    <> " === 2) {\n"
                    <> p2
                    <> "  }\n"
                    <> "  if ("
                    <> numVar
                    <> " === 1) {\n"
                    <> p1
                    <> "  }\n"
                    <> "  if ("
                    <> numVar
                    <> " < 3) {\n"
                    <> "    return \\"
                    <> RuntimeNames.curryFallback
                    <> "($__impl, \\func_get_args(), 3);\n"
                    <> "  }\n"
              [ a0, a1, a2, a3 ] ->
                let
                  a0Var = "$" <> safeName a0.name
                  a1Var = "$" <> safeName a1.name
                  a2Var = "$" <> safeName a2.name
                  a3Var = "$" <> safeName a3.name
                  p3 =
                    "    return function(" <> a3Var <> ") use ($__impl, " <> a0Var <> ", " <> a1Var
                      <> ", "
                      <> a2Var
                      <> ") { "
                      <> retImpl 1
                      <> " };\n"
                  p2Inner =
                    "return function(" <> a3Var <> ") use ($__impl, " <> a0Var <> ", " <> a1Var
                      <> ", "
                      <> a2Var
                      <> ") { "
                      <> retImpl 1
                      <> " };"
                  p2Body =
                    if noOverApp then
                      "if (\\func_num_args() < 2) { " <> p2Inner <> " } return " <> callWithImpl <>
                        ";"
                    else
                      "$__n = \\func_num_args(); if ($__n < 2) { " <> p2Inner <> " } $__r = "
                        <> callWithImpl
                        <>
                          "; return $__n > 2 ? $__r(...\\array_slice(\\func_get_args(), 2)) : $__r;"
                  p2 =
                    "    return function(" <> a2Var <> ", " <> a3Var <> " = null) use ($__impl, "
                      <> a0Var
                      <> ", "
                      <> a1Var
                      <> ") { "
                      <> p2Body
                      <> " };\n"
                in
                  (if noOverApp then "  $__num = \\func_num_args();\n" else "")
                    <> "  if ($__num === 3) {\n"
                    <> p3
                    <> "  }\n"
                    <> "  if ($__num === 2) {\n"
                    <> p2
                    <> "  }\n"
                    <> "  if ($__num < 4) {\n"
                    <> "    return \\"
                    <> RuntimeNames.curryFallback
                    <> "($__impl, \\func_get_args(), 4);\n"
                    <> "  }\n"
              _ ->
                let
                  prevStr = show (nArgs - 1)
                  lastBranch = case fastLastPartial of
                    Just p -> "  if ($__num === " <> prevStr <> ") {\n" <> p <> "  }\n"
                    Nothing -> ""
                in
                  (if noOverApp then "  $__num = \\func_num_args();\n" else "")
                    <> lastBranch
                    <> "  if ($__num < "
                    <> nStr
                    <> ") {\n"
                    <> "    return \\"
                    <> RuntimeNames.curryFallback
                    <> "($__impl, \\func_get_args(), "
                    <> nStr
                    <> ");\n"
                    <> "  }\n"
            outerBody =
              if noOverApp then
                underAppCheck
                  <> "  return "
                  <> callWithImpl
                  <> ";\n"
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

curryBody :: PrinterContext -> Boolean -> Int -> Array PhpExpr -> String
curryBody ctx noOverApp nArgs stmts = curryBodyWithPartial ctx noOverApp nArgs Nothing stmts

curryBodyWithPartial :: PrinterContext -> Boolean -> Int -> Maybe String -> Array PhpExpr -> String
curryBodyWithPartial ctx noOverApp nArgs mbPartial stmts =
  let
    nStr = show nArgs
    directStmts =
      if Array.null stmts then ""
      else "  " <> joinWith ";\n  " (map (printExprWith ctx) stmts) <> ";\n"
    underAppBody = case mbPartial of
      Just custom -> custom
      Nothing ->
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
        <> directStmts
    else
      "  $__num = \\func_num_args();\n"
        <>
          ( if nArgs == 1 then ""
            else
              "  if ($__num < " <> nStr <> ") {\n"
                <> underAppBody
                <> "  }\n"
          )
        <> printCurryStatements ctx stmts
        <> "  __end:\n"
        <> "  return $__num > "
        <> nStr
        <> " ? $__res(...\\array_slice(\\func_get_args(), "
        <> nStr
        <> ")) : $__res;\n"

-- | Returns converge before the shared overapplication check. Rewriting stays
-- | inside the current function; nested callable bodies keep their own returns.
printCurryStatements :: PrinterContext -> Array PhpExpr -> String
printCurryStatements ctx stmts =
  let
    rewritten = replaceReturn stmts
  in
    if Array.null rewritten then ""
    else "  " <> joinWith ";\n  " (map (printExprWith ctx) rewritten) <> ";\n"

-- Capture slots are reloaded for every invocation, preserving PHP's by-value
-- use bindings. Only the analysis in CompactLoops can create this AST node.
genCompactFunction
  :: PrinterContext
  -> Array String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> String
genCompactFunction ctx captures args retType stmts =
  let
    names = map (\v -> "$" <> safeName v) captures
    field i = "__capture" <> show i
    declarations = mapWithIndex (\i _ -> "  private $" <> field i <> ";") captures
    initialize = mapWithIndex (\i v -> "$this->" <> field i <> " = " <> v <> ";") names
    reload = mapWithIndex (\i v -> v <> " = $this->" <> field i <> ";") names
    params = map
      ( \a -> (if a.type_ == "mixed" || a.type_ == "" then "" else a.type_ <> " ") <> "$" <>
          safeName a.name
      )
      args
    noOverApp = isNonCallablePhpType retType && not (containsClosure stmts)
  in
    "new class(" <> joinWith ", " names <> ") implements Phpurs_InternalCallable {\n"
      <> joinWith "\n" declarations
      <> "\n"
      <> "  public function __construct("
      <> joinWith ", " names
      <> ") { "
      <> joinWith " " initialize
      <> " }\n"
      <> "  public function __invoke("
      <> joinWith ", " params
      <> ") {\n"
      <> joinWith "\n" reload
      <> "\n"
      <> curryBody ctx noOverApp (length args) stmts
      <> "  }\n}"

printExpr :: Map String Int -> PhpExpr -> String
printExpr allArities = printExprWith (emptyContext allArities)

printExprWith :: PrinterContext -> PhpExpr -> String
printExprWith ctx expr = case expr of
  PhpCompactLoop _ _ _ _ -> "/* ERROR: PhpCompactLoop inside expression */"
  PhpCompactFunction captures args retType stmts -> genCompactFunction ctx captures args retType
    stmts
  PhpNativeFunction _ _ _ _ -> "/* ERROR: PhpNativeFunction inside expression */"
  PhpUncurriedFunction _ _ _ _ -> "/* ERROR: PhpUncurriedFunction inside expression */"
  PhpPrivateFunction _ _ _ _ -> "/* ERROR: PhpPrivateFunction inside expression */"
  PhpGlobalAssign _ _ -> "/* ERROR: PhpGlobalAssign inside expression */"
  PhpFunction captures args retType stmts ->
    genCurryWith ctx args retType captures stmts
  PhpVar ident -> "$" <> safeName ident
  PhpGlobalVar mbMod ident -> printGlobal ctx.arities mbMod ident
  PhpGlobalSlot key -> "$GLOBALS['" <> key <> "']"
  PhpDirectCall name args ->
    let
      argsStr = joinWith ", " (map (printExprWith ctx) args)
    in
      printGlobal ctx.arities Nothing name <> "(" <> argsStr <> ")"
  PhpNamedCall name args -> name <> "(" <> joinWith ", " (map (printExprWith ctx) args) <> ")"
  PhpCall _ _ -> printCall ctx (printExprWith ctx) expr
  PhpInt i -> showInt32Impl i
  PhpNumber n -> case show n of
    "Infinity" -> "\\INF"
    "-Infinity" -> "-\\INF"
    "NaN" -> "\\NAN"
    s -> s
  PhpString s -> "\"" <> escapePhpStringImpl s <> "\""
  PhpBoolean b -> if b then "true" else "false"
  PhpNull -> "null"
  PhpArray arr -> "[" <> joinWith ", " (map (printExprWith ctx) arr) <> "]"
  PhpAssocArray arr -> "(object)["
    <> joinWith ", "
      (map (\item -> "\"" <> safeName item.key <> "\" => " <> printExprWith ctx item.value) arr)
    <> "]"
  PhpPropertyAccess e prop -> "(" <> printExprWith ctx e <> ")->{'" <> safeName prop <> "'}"
  PhpRecordAccess e prop -> "(" <> printExprWith ctx e <> ")->{'" <> safeName prop <> "'}"
  PhpArrayIndex arr i -> "(" <> printExprWith ctx arr <> ")[" <> printExprWith ctx i <> "]"
  PhpClone obj -> "clone " <> printExprWith ctx obj
  PhpAssign ident v -> "$" <> safeName ident <> " = " <> printExprWith ctx v
  PhpAssignExpr left v -> printExprWith ctx left <> " = " <> printExprWith ctx v
  PhpIf cond thenStmts elseStmts ->
    case extractSwitch expr of
      Just sw | length sw.cases >= 2 -> printExprWith ctx
        ( PhpSwitch sw.subject
            (map (\branch -> { matchCases: [ branch.val ], stmts: branch.body }) sw.cases)
            (Just sw.defaultBody)
        )
      _ ->
        let
          thenBody = joinWith ";\n" (map (printExprWith ctx) thenStmts) <> ";"
        in
          "if (" <> printExprWith ctx cond <> ") {\n" <> thenBody <> "\n}" <>
            ( if length elseStmts > 0 then " else {\n"
                <> (joinWith ";\n" (map (printExprWith ctx) elseStmts) <> ";")
                <> "\n}"
              else ""
            )

  PhpThrow v -> "throw new \\Exception(" <> printExprWith ctx v <> ")"
  PhpInstanceOf v cls -> printExprWith ctx v <> " instanceof " <> cls
  PhpMatch subj cases defExpr -> printMatch ctx subj cases defExpr
  PhpTernary cond t e -> "(" <> printExprWith ctx cond <> " ? " <> printExprWith ctx t <> " : "
    <> printExprWith ctx e
    <> ")"
  PhpReturn v -> "return " <> printExprWith ctx v
  PhpBinOp op left right -> "(" <> printExprWith ctx left <> " " <> op <> " "
    <> printExprWith ctx right
    <> ")"
  -- Preserve the historical spacing of the former empty-left `PhpBinOp` form.
  PhpUnaryOp op value -> "(" <> " " <> op <> " " <> printExprWith ctx value <> ")"
  PhpWhile cond stmts -> "while (" <> printExprWith ctx cond <> ") {\n"
    <> joinWith ";\n" (map (printExprWith ctx) stmts)
    <> ";\n}"
  PhpTryCatch tryStmts errVar catchStmts ->
    "try {\n"
      <>
        ( if Array.null tryStmts then ""
          else joinWith ";\n" (map (printExprWith ctx) tryStmts) <> ";\n"
        )
      <> "} catch (\\Throwable $"
      <> safeName errVar
      <> ") {\n"
      <>
        ( if Array.null catchStmts then ""
          else joinWith ";\n" (map (printExprWith ctx) catchStmts) <> ";\n"
        )
      <> "}"
  PhpContinue -> "continue /*__LVL__*/"
  PhpRaw raw -> raw
  PhpUnset name -> "unset($" <> name <> ")"
  PhpNew cls [] -> cls <> "::$instance"
  PhpNew cls args -> "new " <> cls <> "(" <> joinWith ", " (map (printExprWith ctx) args) <> ")"
  PhpGoto lbl -> "goto " <> safeName lbl <> ";"
  PhpLabel lbl -> safeName lbl <> ":"
  PhpSwitch subject cases defaultStmts -> printSwitch ctx subject cases defaultStmts

-- | Preserve the printer's existing support for up to fifteen nested switches.
-- | A switch adds one I marker to continue; the enclosing loop adds one level.

printSwitch
  :: PrinterContext
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> String
printSwitch ctx subject cases defaultStmts =
  let
    printCase c = joinWith "\n" (map (\m -> "case " <> printExprWith ctx m <> ":") c.matchCases)
      <> "\n"
      <> replaceAll (Pattern "/*__LVL__*/") (Replacement "I/*__LVL__*/")
        (joinWith ";\n" (map (printExprWith ctx) c.stmts) <> ";")
      <> "\nbreak;"
    casesStr = joinWith "\n" (map printCase cases)
    defaultStr = case defaultStmts of
      Just stmts -> "default:\n"
        <> replaceAll (Pattern "/*__LVL__*/") (Replacement "I/*__LVL__*/")
          (joinWith ";\n" (map (printExprWith ctx) stmts) <> ";")
        <> "\nbreak;"
      Nothing -> ""
  in
    "switch (" <> printExprWith ctx subject <> ") {\n" <> casesStr <> "\n" <> defaultStr <> "\n}"

printMatch
  :: PrinterContext
  -> PhpExpr
  -> Array { val :: PhpExpr, body :: PhpExpr }
  -> PhpExpr
  -> String
printMatch ctx subj cases defExpr =
  let
    printCase { val, body } = printExprWith ctx val <> " => " <> printExprWith ctx body
    casesStr = joinWith ", " (map printCase cases)
    defStr = "default => " <> printExprWith ctx defExpr
  in
    "match (" <> printExprWith ctx subj <> ") { " <> casesStr
      <> (if length cases > 0 then ", " else "")
      <> defStr
      <> " }"
