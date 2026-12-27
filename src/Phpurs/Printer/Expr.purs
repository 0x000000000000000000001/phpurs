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
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.String (Pattern(..), Replacement(..), joinWith, replaceAll)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), PhpParam, directExactArityOffset, foreignValueArity)
import Phpurs.PhpAst.Analysis (flattenCalls)
import Phpurs.PhpAst.Traversal (containsClosure)
import Phpurs.Printer.Call (printCall)
import Phpurs.Printer.Context (PrinterContext, emptyContext)
import Phpurs.Printer.Curry as Curry
import Phpurs.Printer.Names (globalIdentifier, nativeName, printGlobal, safeName)
import Phpurs.Printer.NonCallable (allReturnsNonCallable, isNonCallablePhpType)
import Phpurs.Printer.Partial (formatParams)
import Phpurs.Printer.Support (extractSwitch, printIndentedStmts, printReturnType)
import Phpurs.RuntimeNames as RuntimeNames

foreign import showInt32Impl :: Int -> String

foreign import escapePhpStringImpl :: String -> String

genNativeCurry
  :: PrinterContext
  -> String
  -> Array PhpParam
  -> String
  -> Array PhpExpr
  -> String
genNativeCurry = genNativeCurryWithRoot false

printNativeOverAppTail :: Boolean -> Boolean -> String -> String
printNativeOverAppTail compactRoot needsEnd nStr =
  (if needsEnd then "  __end:\n" else "")
    <>
      ( if compactRoot then
          "  if ($__res instanceof " <> RuntimeNames.internalCallableInterface
            <> ") { $__res = \\Closure::fromCallable($__res); }\n"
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
  -> Array PhpParam
  -> String
  -> Array PhpExpr
  -> String
genNativeCurryWithRoot compactRoot ctx name args retType stmts =
  let
    render = printExprWith ctx
    argStr = formatParams true true args
    retStr = printReturnType retType
    nStr = show (length args)
    noOverApp = not compactRoot
      && (isNonCallablePhpType retType || allReturnsNonCallable (map _.name args) stmts)
    bodyTail =
      if noOverApp then printIndentedStmts render stmts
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
  -> Array PhpParam
  -> String
  -> Array String
  -> Array PhpExpr
  -> String
genCurry allArities = Curry.genCurryWith (printExprWith (emptyContext allArities))

-- | Capture slots are reloaded for every invocation, preserving PHP's by-value
-- | use bindings. Only the unary analysis in CompactLoops creates this AST node.
genCompactFunction
  :: PrinterContext
  -> Array String
  -> Array PhpParam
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
    "new class(" <> joinWith ", " names <> ") implements " <> RuntimeNames.internalCallableInterface
      <> " {\n"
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
      <> Curry.curryBody (printExprWith ctx) noOverApp stmts
      <> "  }\n}"

printExpr :: Map String Int -> PhpExpr -> String
printExpr allArities = printExprWith (emptyContext allArities)

tryPrintDirectEffCall
  :: PrinterContext -> (PhpExpr -> String) -> String -> Array PhpExpr -> Maybe String
tryPrintDirectEffCall ctx render name args
  | name /= RuntimeNames.qualified RuntimeNames.executeEffect = Nothing
  | otherwise = case args of
      [ inner ] -> case flattenCalls inner of
        Tuple (PhpGlobalVar mbMod ident) callArgs | not (Array.null callArgs) ->
          let
            n = Array.length callArgs
            effKey = safeName (globalIdentifier mbMod ident <> "__phpurs_eff")
          in
            case Map.lookup effKey ctx.arities of
              Just rawArity
                | rawArity == -(n) - directExactArityOffset
                    ||
                      ( rawArity < foreignValueArity && rawArity > -directExactArityOffset &&
                          rawArity == -(n) - 1
                      ) ->
                    Just (nativeName mbMod ident <> "__phpurs_eff" <> printArgList render callArgs)
              _ -> Nothing
        _ -> Nothing
      _ -> Nothing

-- | Exhaustive dispatch across every `PhpExpr` constructor so adding an AST
-- | form requires an explicit printing decision. `PhpUnaryOp` keeps the
-- | leading space from the historical empty-left `PhpBinOp` form.
printExprWith :: PrinterContext -> PhpExpr -> String
printExprWith ctx expr = case expr of
  PhpCompactFunction caps args ret stmts -> genCompactFunction ctx caps args ret stmts
  PhpFunction caps args ret stmts -> Curry.genCurryWith render args ret caps stmts
  PhpVar ident -> "$" <> safeName ident
  PhpGlobalVar mbMod ident -> printGlobal ctx.arities mbMod ident
  PhpGlobalSlot key -> "$GLOBALS['" <> key <> "']"
  PhpDirectCall name args -> printGlobal ctx.arities Nothing name <> printArgList render args
  PhpNamedCall name args ->
    case tryPrintDirectEffCall ctx render name args of
      Just direct -> direct
      Nothing -> name <> printArgList render args
  PhpCall callee args -> printCall ctx render callee args
  PhpInt i -> showInt32Impl i
  PhpNumber n -> printNumber n
  PhpString s -> "\"" <> escapePhpStringImpl s <> "\""
  PhpBoolean b -> if b then "true" else "false"
  PhpNull -> "null"
  PhpArray arr -> "[" <> joinWith ", " (map render arr) <> "]"
  PhpAssocArray arr -> printAssocArray render arr
  PhpPropertyAccess e prop -> "(" <> render e <> ")->{'" <> safeName prop <> "'}"
  PhpRecordAccess e prop -> "(" <> render e <> ")->{'" <> safeName prop <> "'}"
  PhpArrayIndex arr i -> "(" <> render arr <> ")[" <> render i <> "]"
  PhpClone obj -> "clone " <> render obj
  PhpAssign ident v -> "$" <> safeName ident <> " = " <> render v
  PhpAssignExpr left v -> render left <> " = " <> render v
  PhpInstanceOf v cls -> render v <> " instanceof " <> cls
  PhpTernary c t e -> "(" <> render c <> " ? " <> render t <> " : " <> render e <> ")"
  PhpReturn v -> "return " <> render v
  PhpBinOp op l r -> "(" <> render l <> " " <> op <> " " <> render r <> ")"
  PhpUnaryOp op value -> "( " <> op <> " " <> render value <> ")"
  PhpRaw raw -> raw
  PhpNew cls args -> printNew render cls args
  PhpIf cond thenStmts elseStmts -> printIf render expr cond thenStmts elseStmts
  PhpMatch subj cases defExpr -> printMatch render subj cases defExpr
  PhpSwitch subj cases defStmts -> printSwitch render subj cases defStmts
  PhpWhile cond stmts -> printWhile render cond stmts
  PhpTryCatch tryS errVar catchS -> printTryCatch render tryS errVar catchS
  PhpThrow v -> "throw new \\Exception(" <> render v <> ")"
  PhpContinue -> "continue /*__LVL__*/"
  PhpUnset name -> "unset($" <> safeName name <> ")"
  PhpGoto lbl -> "goto " <> safeName lbl <> ";"
  PhpLabel lbl -> safeName lbl <> ":"
  PhpCompactLoop _ _ _ _ -> "/* ERROR: PhpCompactLoop inside expression */"
  PhpNativeFunction _ _ _ _ -> "/* ERROR: PhpNativeFunction inside expression */"
  PhpUncurriedFunction _ _ _ _ -> "/* ERROR: PhpUncurriedFunction inside expression */"
  PhpPrivateFunction _ _ _ _ -> "/* ERROR: PhpPrivateFunction inside expression */"
  PhpGlobalAssign _ _ -> "/* ERROR: PhpGlobalAssign inside expression */"
  where
  render = printExprWith ctx

printArgList :: (PhpExpr -> String) -> Array PhpExpr -> String
printArgList render args = "(" <> joinWith ", " (map render args) <> ")"

printNew :: (PhpExpr -> String) -> String -> Array PhpExpr -> String
printNew _ cls [] = cls <> "::$instance"
printNew render cls args = "new " <> cls <> printArgList render args

printWhile :: (PhpExpr -> String) -> PhpExpr -> Array PhpExpr -> String
printWhile render cond stmts =
  "while (" <> render cond <> ") {\n" <> joinWith ";\n" (map render stmts) <> ";\n}"

printNumber :: Number -> String
printNumber n
  | n == 0.0 && 1.0 / n < 0.0 = "-0.0"
  | otherwise = case show n of
      "Infinity" -> "\\INF"
      "-Infinity" -> "-\\INF"
      "NaN" -> "\\NAN"
      s -> s

printAssocArray :: (PhpExpr -> String) -> Array { key :: String, value :: PhpExpr } -> String
printAssocArray render arr =
  "(object)["
    <> joinWith ", "
      (map (\item -> "\"" <> safeName item.key <> "\" => " <> render item.value) arr)
    <> "]"

printIf :: (PhpExpr -> String) -> PhpExpr -> PhpExpr -> Array PhpExpr -> Array PhpExpr -> String
printIf render expr cond thenStmts elseStmts =
  case extractSwitch expr of
    Just sw | length sw.cases >= 2 ->
      printSwitch render sw.subject
        (map (\branch -> { matchCases: [ branch.val ], stmts: branch.body }) sw.cases)
        (Just sw.defaultBody)
    _ ->
      let
        thenBody = joinWith ";\n" (map render thenStmts) <> ";"
      in
        "if (" <> render cond <> ") {\n" <> thenBody <> "\n}" <>
          ( if length elseStmts > 0 then " else {\n"
              <> (joinWith ";\n" (map render elseStmts) <> ";")
              <> "\n}"
            else ""
          )

printTryCatch :: (PhpExpr -> String) -> Array PhpExpr -> String -> Array PhpExpr -> String
printTryCatch render tryStmts errVar catchStmts =
  "try {\n"
    <>
      ( if Array.null tryStmts then ""
        else joinWith ";\n" (map render tryStmts) <> ";\n"
      )
    <> "} catch (\\Throwable $"
    <> safeName errVar
    <> ") {\n"
    <>
      ( if Array.null catchStmts then ""
        else joinWith ";\n" (map render catchStmts) <> ";\n"
      )
    <> "}"

-- | Preserve the printer's existing support for up to fifteen nested switches.
-- | A switch adds one I marker to continue; the enclosing loop adds one level.
printSwitch
  :: (PhpExpr -> String)
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> String
printSwitch render subject cases defaultStmts =
  let
    printBody stmts =
      replaceAll (Pattern "/*__LVL__*/") (Replacement "I/*__LVL__*/")
        (joinWith ";\n" (map render stmts) <> ";")
        <> "\nbreak;"
    printCase c = joinWith "\n" (map (\m -> "case " <> render m <> ":") c.matchCases)
      <> "\n"
      <> printBody c.stmts
    casesStr = joinWith "\n" (map printCase cases)
    defaultStr = case defaultStmts of
      Just stmts -> "default:\n" <> printBody stmts
      Nothing -> ""
  in
    "switch (" <> render subject <> ") {\n" <> casesStr <> "\n" <> defaultStr <> "\n}"

printMatch
  :: (PhpExpr -> String)
  -> PhpExpr
  -> Array { val :: PhpExpr, body :: PhpExpr }
  -> PhpExpr
  -> String
printMatch render subj cases defExpr =
  let
    printCase { val, body } = render val <> " => " <> render body
    casesStr = joinWith ", " (map printCase cases)
    defStr = "default => " <> render defExpr
  in
    "match (" <> render subj <> ") { " <> casesStr
      <> (if length cases > 0 then ", " else "")
      <> defStr
      <> " }"
