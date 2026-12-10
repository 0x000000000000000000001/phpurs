-- | Generate exact-arity private PHP bodies and their currying wrappers.
module Phpurs.Printer.DeclExact
  ( exactArgStr
  , exactBodies
  , exactReturnType
  , genExactFunction
  , genExactWrapper
  ) where

import Prelude

import Data.Array (length)
import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), PhpFile, PhpParam, nonCallableMarker)
import Phpurs.PhpAst.Traversal (containsClosure)
import Phpurs.Printer.Context (PrinterContext, exactSuffix)
import Phpurs.Printer.Expr (printExprWith)
import Phpurs.Printer.Names (safeFuncName, safeName)
import Phpurs.Printer.Partial (fastPartialBranches, formatParams, varNames)
import Phpurs.Printer.Support (printIndentedStmts, printReturnType)
import Phpurs.RuntimeNames as RuntimeNames

-- | The exact body has the same first-parameter check as the public wrapper,
-- | but requires every argument and returns without the Closure union.
exactArgStr :: Array PhpParam -> String
exactArgStr = formatParams true false

exactReturnType :: String -> String
exactReturnType retType =
  if retType == "" || retType == "mixed" || retType == "\\Closure" || retType == nonCallableMarker then
    ""
  else ": " <> retType

genExactFunction
  :: PrinterContext
  -> String
  -> Array PhpParam
  -> String
  -> Array PhpExpr
  -> String
genExactFunction ctx name args retType stmts =
  let
    statements = printIndentedStmts (printExprWith ctx) stmts
    resultType = if containsClosure stmts then printReturnType retType else exactReturnType retType
  in
    "function " <> safeFuncName name <> exactSuffix <> "(" <> exactArgStr args <> ")" <> resultType
      <> " {\n"
      <> statements
      <> "}"

genExactFastPartial :: String -> Array PhpParam -> String -> Boolean -> String
genExactFastPartial name args callArgs noOverApp =
  if length args >= 2 && Array.all (\a -> a.type_ /= "&") args then
    let
      exactCall = safeFuncName name <> exactSuffix <> "(" <> callArgs <> ")"
    in
      fastPartialBranches Nothing noOverApp exactCall args
  else ""

genExactWrapper :: Boolean -> String -> Array PhpParam -> String -> String
genExactWrapper noOverApp name args retType =
  let
    nStr = show (length args)
    callArgs = varNames args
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
    "function " <> safeFuncName name <> "(" <> formatParams true true args <> ")"
      <> printReturnType retType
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

declaredFunctionNames :: PhpFile -> Set String
declaredFunctionNames file = Set.fromFoldable $ Array.mapMaybe
  ( \decl -> case decl.expression of
      PhpNativeFunction name _ _ _ -> Just (safeFuncName name)
      PhpUncurriedFunction name _ _ _ -> Just (safeFuncName name)
      PhpPrivateFunction name _ _ _ -> Just (safeFuncName name)
      PhpCompactLoop name _ _ _ -> Just (safeFuncName name)
      _ -> Nothing
  )
  file.decls

-- | Every non-colliding `PhpNativeFunction` with positive exact arity and no
-- | by-reference parameters gets a `__phpurs_exact` body; external positive
-- | arities in `allArities` also provide exact bodies emitted by their
-- | defining module or FFI wrapper.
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
      | Set.member (safeFuncName name <> exactSuffix) declared = Nothing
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
