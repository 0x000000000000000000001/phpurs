-- | General ASCII fast-path hoisting for TCO loops indexing an invariant
-- | `String` parameter via `Data.String.CodeUnits.charAt` / `slice`.
-- |
-- | Verifies `phpurs_cu_is_ascii_prefix($s, \strlen($s))` once before the
-- | `tco_loop_*` label; inside the loop, ASCII strings index `$s[$idx]` and
-- | `\substr($s, $a, $b - $a)` directly with zero userland call overhead while
-- | non-ASCII strings fall back verbatim to the UTF-16-exact runtime helpers.
module Phpurs.PhpPass.StringCursor.AsciiIndex
  ( tryHoistAsciiIndex
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.Maybe (Maybe(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children, mapChildren)

charAtHelper :: String
charAtHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_char_at"

asciiPrefixHelper :: String
asciiPrefixHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix"

tryHoistAsciiIndex :: Array String -> Array PhpExpr -> Array PhpExpr
tryHoistAsciiIndex paramNames origBody = case A.uncons origBody of
  Just { head: PhpLabel label, tail } ->
    case A.find (\p -> isInvariantCharAtParam p tail) paramNames of
      Nothing -> origBody
      Just sVar ->
        let
          lenVar = "__cu_len_" <> sVar
          ascVar = "__cu_asc_" <> sVar
          initStmts =
            [ PhpAssign lenVar (PhpNamedCall "\\strlen" [ PhpVar sVar ])
            , PhpAssign ascVar (PhpNamedCall asciiPrefixHelper [ PhpVar sVar, PhpVar lenVar ])
            ]
          rewrittenTail = map (rewriteIndexedExpr sVar lenVar ascVar) tail
        in
          initStmts <> [ PhpLabel label ] <> rewrittenTail
  _ -> origBody

isInvariantCharAtParam :: String -> Array PhpExpr -> Boolean
isInvariantCharAtParam sVar stmts =
  not (any (assignsVar sVar) stmts)
    && any (usesCharAtOn sVar) stmts

assignsVar :: String -> PhpExpr -> Boolean
assignsVar target = case _ of
  PhpAssign v rhs -> v == target || assignsVar target rhs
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
  _ -> false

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
  PhpCall (PhpGlobalVar (Just [ "Data", "String", "CodeUnits" ]) "slice") [ a, b, PhpVar v ]
    | v == sVar && isSimpleIndex a && isSimpleIndex b ->
        let
          nonNeg = PhpBinOp "&&" (PhpBinOp ">=" a (PhpInt 0)) (PhpBinOp ">" b a)
          asciiSlice = PhpTernary nonNeg
            (PhpNamedCall "\\substr" [ PhpVar sVar, a, PhpBinOp "-" b a ])
            (PhpTernary (PhpBinOp "<=" b a) (PhpString "") expr)
        in
          PhpTernary (PhpVar ascVar) asciiSlice expr
  other -> mapChildren (rewriteIndexedExpr sVar lenVar ascVar) other
