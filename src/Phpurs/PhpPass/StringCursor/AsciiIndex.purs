-- | General ASCII fast-path hoisting for TCO loops indexing an invariant
-- | `String` parameter via `Data.String.CodeUnits.{charAt, slice, length}`.
-- |
-- | Verifies `phpurs_cu_is_ascii_prefix($s, \strlen($s))` once before the
-- | `tco_loop_*` label (whether at function entry or after local `LetRec`
-- | initialization statements); inside the loop, ASCII strings index `$s[$idx]`
-- | and `\substr($s, $a, $b - $a)` directly with zero userland call overhead
-- | while non-ASCII strings fall back verbatim to the UTF-16-exact helpers.
module Phpurs.PhpPass.StringCursor.AsciiIndex
  ( tryHoistAsciiIndex
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.Maybe (Maybe(..))
import Data.String as String
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children, mapChildren)

charAtHelper :: String
charAtHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_char_at"

lenHelper :: String
lenHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_length"

sliceDirectFn :: String
sliceDirectFn = "\\Data\\String\\CodeUnits\\majData_majString_majCodemajUnits_slice__phpurs_exact"

asciiPrefixHelper :: String
asciiPrefixHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix"

isTcoLabel :: PhpExpr -> Boolean
isTcoLabel = case _ of
  PhpLabel lbl -> String.take 9 lbl == "tco_loop_"
  _ -> false

tryHoistAsciiIndex :: Array String -> Array PhpExpr -> Array PhpExpr
tryHoistAsciiIndex paramNames origBody = case A.findIndex isTcoLabel origBody of
  Nothing -> origBody
  Just idx ->
    let
      prefix = A.take idx origBody
      loopPart = A.drop idx origBody
    in
      case A.uncons loopPart of
        Just { head: lbl@(PhpLabel _), tail } ->
          case A.find (\p -> isInvariantCharAtParam p prefix tail) paramNames of
            Nothing -> origBody
            Just sVar ->
              let
                lenVar = "__cu_len_" <> sVar
                ascVar = "__cu_asc_" <> sVar
                initStmts =
                  [ PhpAssign lenVar (PhpNamedCall "\\strlen" [ PhpVar sVar ])
                  , PhpAssign ascVar (PhpNamedCall asciiPrefixHelper [ PhpVar sVar, PhpVar lenVar ])
                  ]
                rewrittenPrefix = map (rewriteLenExpr sVar lenVar ascVar) prefix
                rewrittenTail = map (rewriteIndexedExpr sVar lenVar ascVar) tail
              in
                if any hasControlFlow prefix then
                  prefix <> initStmts <> [ lbl ] <> rewrittenTail
                else
                  initStmts <> rewrittenPrefix <> [ lbl ] <> rewrittenTail
        _ -> origBody

hasControlFlow :: PhpExpr -> Boolean
hasControlFlow = case _ of
  PhpIf _ _ _ -> true
  PhpWhile _ _ -> true
  PhpSwitch _ _ _ -> true
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpGoto _ -> true
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any hasControlFlow (children other)

isInvariantCharAtParam :: String -> Array PhpExpr -> Array PhpExpr -> Boolean
isInvariantCharAtParam sVar prefix tail =
  not (any (assignsVar sVar) prefix)
    && not (any (assignsVar sVar) tail)
    && any (usesCharAtOn sVar) tail

assignsVar :: String -> PhpExpr -> Boolean
assignsVar target = case _ of
  PhpAssign v rhs -> v == target || assignsVar target rhs
  PhpAssignExpr (PhpVar v) rhs -> v == target || assignsVar target rhs
  PhpUnset v -> v == target
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any (assignsVar target) (children other)

usesCharAtOn :: String -> PhpExpr -> Boolean
usesCharAtOn sVar = case _ of
  PhpNamedCall fn [ PhpVar v, idx ]
    | fn == charAtHelper && v == sVar && isSimpleIndex idx -> true
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any (usesCharAtOn sVar) (children other)

isSimpleIndex :: PhpExpr -> Boolean
isSimpleIndex = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpBinOp op a b | op == "+" || op == "-" -> isAtom a && isAtom b
  _ -> false
  where
  isAtom = case _ of
    PhpVar _ -> true
    PhpInt _ -> true
    _ -> false

rewriteLenExpr :: String -> String -> String -> PhpExpr -> PhpExpr
rewriteLenExpr sVar lenVar ascVar expr = case expr of
  PhpFunction _ _ _ _ -> expr
  PhpCompactFunction _ _ _ _ -> expr
  PhpNamedCall fn [ PhpVar v ] | fn == lenHelper && v == sVar ->
    PhpTernary (PhpVar ascVar) (PhpVar lenVar) expr
  other -> mapChildren (rewriteLenExpr sVar lenVar ascVar) other

rewriteIndexedExpr :: String -> String -> String -> PhpExpr -> PhpExpr
rewriteIndexedExpr sVar lenVar ascVar expr = case expr of
  PhpFunction _ _ _ _ -> expr
  PhpCompactFunction _ _ _ _ -> expr
  PhpNamedCall fn [ PhpVar v, idx ]
    | fn == charAtHelper && v == sVar && isSimpleIndex idx ->
        let
          inBounds = PhpBinOp "&&"
            (PhpBinOp ">=" idx (PhpInt 0))
            (PhpBinOp "<" idx (PhpVar lenVar))
          asciiHit = PhpTernary inBounds (PhpArrayIndex (PhpVar sVar) idx) PhpNull
        in
          PhpTernary (PhpVar ascVar) asciiHit expr
  PhpNamedCall fn [ PhpVar v ] | fn == lenHelper && v == sVar ->
    PhpTernary (PhpVar ascVar) (PhpVar lenVar) expr
  PhpCall (PhpGlobalVar (Just [ "Data", "String", "CodeUnits" ]) "slice") [ a, b, PhpVar v ]
    | v == sVar && isSimpleIndex a && isSimpleIndex b ->
        rewriteSlice sVar ascVar a b expr
  PhpDirectCall fn [ a, b, PhpVar v ]
    | fn == sliceDirectFn && v == sVar && isSimpleIndex a && isSimpleIndex b ->
        rewriteSlice sVar ascVar a b expr
  other -> mapChildren (rewriteIndexedExpr sVar lenVar ascVar) other

rewriteSlice :: String -> String -> PhpExpr -> PhpExpr -> PhpExpr -> PhpExpr
rewriteSlice sVar ascVar a b orig =
  let
    nonNeg = PhpBinOp "&&" (PhpBinOp ">=" a (PhpInt 0)) (PhpBinOp ">" b a)
    asciiSlice = PhpTernary nonNeg
      (PhpNamedCall "\\substr" [ PhpVar sVar, a, PhpBinOp "-" b a ])
      (PhpTernary (PhpBinOp "<=" b a) (PhpString "") orig)
  in
    PhpTernary (PhpVar ascVar) asciiSlice orig
