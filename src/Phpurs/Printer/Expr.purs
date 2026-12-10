-- | Render PHP expressions, calls and currying forms.
module Phpurs.Printer.Expr
  ( genCurry
  , genNativeCurry
  , genNativeCurryWithRoot
  , printExpr
  , printExprWith
  ) where

import Prelude

import Data.Array (length, mapWithIndex)
import Data.Array as Array
import Data.Map (Map)
import Data.Maybe (Maybe(..))
import Data.String (Pattern(..), Replacement(..), joinWith, replaceAll)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.Printer.Context (PrinterContext, emptyContext)
import Phpurs.Printer.Curry as Curry
import Phpurs.Printer.Names (printGlobal, safeName)
import Phpurs.Printer.Support
  ( allReturnsNonCallable
  , containsClosure
  , extractSwitch
  , isNonCallablePhpType
  , printCall
  , printReturnType
  )
import Phpurs.RuntimeNames as RuntimeNames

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

printNativeOverAppTail :: Boolean -> Boolean -> String -> String
printNativeOverAppTail compactRoot needsEnd nStr =
  (if needsEnd then "  __end:\n" else "")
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
    render = printExprWith ctx
    argStr = joinWith ", " (mapWithIndex (Curry.formatCurryParam true true) args)
    retStr = printReturnType retType
    nStr = show (length args)
    noOverApp = not compactRoot
      && (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
      && not (containsClosure stmts)
    bodyTail =
      if noOverApp then Curry.printDirectStatements render stmts
      else
        let
          curried = Curry.printCurryStatementsWithEnd render stmts
        in
          curried.body <> printNativeOverAppTail compactRoot curried.needsEnd nStr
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
        <> bodyTail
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
genCurryWith ctx = Curry.genCurryWith (printExprWith ctx)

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
      <> Curry.curryBody (printExprWith ctx) noOverApp (length args) stmts
      <> "  }\n}"

printExpr :: Map String Int -> PhpExpr -> String
printExpr allArities = printExprWith (emptyContext allArities)

printExprWith :: PrinterContext -> PhpExpr -> String
printExprWith ctx expr = case expr of
  PhpCompactFunction captures args retType stmts ->
    genCompactFunction ctx captures args retType stmts
  PhpFunction captures args retType stmts ->
    genCurryWith ctx args retType captures stmts
  PhpVar ident -> "$" <> safeName ident
  PhpGlobalVar mbMod ident -> printGlobal ctx.arities mbMod ident
  PhpGlobalSlot key -> "$GLOBALS['" <> key <> "']"
  PhpDirectCall name args ->
    printGlobal ctx.arities Nothing name <> "(" <> joinWith ", " (map (printExprWith ctx) args) <>
      ")"
  PhpNamedCall name args -> name <> "(" <> joinWith ", " (map (printExprWith ctx) args) <> ")"
  PhpCall _ _ -> printCall ctx (printExprWith ctx) expr
  PhpInt i -> showInt32Impl i
  PhpNumber n -> printNumber n
  PhpString s -> "\"" <> escapePhpStringImpl s <> "\""
  PhpBoolean b -> if b then "true" else "false"
  PhpNull -> "null"
  PhpArray arr -> "[" <> joinWith ", " (map (printExprWith ctx) arr) <> "]"
  PhpAssocArray arr -> printAssocArray ctx arr
  PhpPropertyAccess e prop -> "(" <> printExprWith ctx e <> ")->{'" <> safeName prop <> "'}"
  PhpRecordAccess e prop -> "(" <> printExprWith ctx e <> ")->{'" <> safeName prop <> "'}"
  PhpArrayIndex arr i -> "(" <> printExprWith ctx arr <> ")[" <> printExprWith ctx i <> "]"
  PhpClone obj -> "clone " <> printExprWith ctx obj
  PhpAssign ident v -> "$" <> safeName ident <> " = " <> printExprWith ctx v
  PhpAssignExpr left v -> printExprWith ctx left <> " = " <> printExprWith ctx v
  PhpInstanceOf v cls -> printExprWith ctx v <> " instanceof " <> cls
  PhpTernary cond t e ->
    "(" <> printExprWith ctx cond <> " ? " <> printExprWith ctx t <> " : " <> printExprWith ctx e
      <> ")"
  PhpReturn v -> "return " <> printExprWith ctx v
  PhpBinOp op left right ->
    "(" <> printExprWith ctx left <> " " <> op <> " " <> printExprWith ctx right <> ")"
  -- Preserve the historical spacing of the former empty-left `PhpBinOp` form.
  PhpUnaryOp op value -> "(" <> " " <> op <> " " <> printExprWith ctx value <> ")"
  PhpRaw raw -> raw
  PhpNew cls [] -> cls <> "::$instance"
  PhpNew cls args -> "new " <> cls <> "(" <> joinWith ", " (map (printExprWith ctx) args) <> ")"
  _ -> printControlExpr ctx expr

printControlExpr :: PrinterContext -> PhpExpr -> String
printControlExpr ctx expr = case expr of
  PhpIf cond thenStmts elseStmts -> printIf ctx expr cond thenStmts elseStmts
  PhpMatch subj cases defExpr -> printMatch ctx subj cases defExpr
  PhpSwitch subject cases defaultStmts -> printSwitch ctx subject cases defaultStmts
  PhpWhile cond stmts ->
    "while (" <> printExprWith ctx cond <> ") {\n"
      <> joinWith ";\n" (map (printExprWith ctx) stmts)
      <> ";\n}"
  PhpTryCatch tryStmts errVar catchStmts -> printTryCatch ctx tryStmts errVar catchStmts
  PhpThrow v -> "throw new \\Exception(" <> printExprWith ctx v <> ")"
  PhpContinue -> "continue /*__LVL__*/"
  PhpUnset name -> "unset($" <> name <> ")"
  PhpGoto lbl -> "goto " <> safeName lbl <> ";"
  PhpLabel lbl -> safeName lbl <> ":"
  PhpCompactLoop _ _ _ _ -> "/* ERROR: PhpCompactLoop inside expression */"
  PhpNativeFunction _ _ _ _ -> "/* ERROR: PhpNativeFunction inside expression */"
  PhpUncurriedFunction _ _ _ _ -> "/* ERROR: PhpUncurriedFunction inside expression */"
  PhpPrivateFunction _ _ _ _ -> "/* ERROR: PhpPrivateFunction inside expression */"
  PhpGlobalAssign _ _ -> "/* ERROR: PhpGlobalAssign inside expression */"
  _ -> ""

printNumber :: Number -> String
printNumber n = case show n of
  "Infinity" -> "\\INF"
  "-Infinity" -> "-\\INF"
  "NaN" -> "\\NAN"
  s -> s

printAssocArray :: PrinterContext -> Array { key :: String, value :: PhpExpr } -> String
printAssocArray ctx arr =
  "(object)["
    <> joinWith ", "
      (map (\item -> "\"" <> safeName item.key <> "\" => " <> printExprWith ctx item.value) arr)
    <> "]"

printIf :: PrinterContext -> PhpExpr -> PhpExpr -> Array PhpExpr -> Array PhpExpr -> String
printIf ctx expr cond thenStmts elseStmts =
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

printTryCatch :: PrinterContext -> Array PhpExpr -> String -> Array PhpExpr -> String
printTryCatch ctx tryStmts errVar catchStmts =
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
