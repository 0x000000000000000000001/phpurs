-- | General ASCII fast-path hoisting for TCO loops indexing an invariant
-- | `String` parameter via `Data.String.CodeUnits.{charAt, slice, take, drop, length}`.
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
import Data.Maybe (Maybe(..), isJust)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), exactSuffix)
import Phpurs.PhpAst.Analysis (allMentionedVars, flattenCalls, isAssignedIn)
import Phpurs.PhpAst.Names (safeFuncName)
import Phpurs.PhpAst.Traversal (children, localChildren, mapChildren)
import Phpurs.PhpPass.StringCursor.Analyze
  ( allocFreshOrDefault
  , asciiCacheSlot
  , cuCharAtHelper
  , cuDropHelper
  , cuIsAsciiPrefixHelper
  , cuLengthHelper
  , regexMatchHelper
  )

takeDirectFn :: String
takeDirectFn =
  "\\Data\\String\\CodeUnits\\" <> safeFuncName "Data_String_CodeUnits_take" <> exactSuffix

sliceDirectFn :: String
sliceDirectFn =
  "\\Data\\String\\CodeUnits\\" <> safeFuncName "Data_String_CodeUnits_slice" <> exactSuffix

asciiCacheHit :: String -> PhpExpr
asciiCacheHit sVar =
  PhpBinOp "===" (PhpVar sVar) (PhpBinOp "??" (PhpGlobalSlot asciiCacheSlot) PhpNull)

isTcoLabel :: PhpExpr -> Boolean
isTcoLabel = case _ of
  PhpLabel lbl -> isJust (String.stripPrefix (Pattern "tco_loop_") lbl)
  _ -> false

tryHoistAsciiIndex :: Array String -> Array PhpExpr -> Array PhpExpr
tryHoistAsciiIndex paramNames origBody
  | any hasRegexMatch origBody = origBody
  | otherwise = case A.findIndex isTcoLabel origBody of
      Nothing -> map rewriteInlineAsciiCache origBody
      Just idx ->
        let
          prefix = A.take idx origBody
          loopPart = A.drop idx origBody
        in
          case A.uncons loopPart of
            Just { head: lbl@(PhpLabel _), tail } ->
              case A.find (\p -> isInvariantCharAtParam p prefix tail) paramNames of
                Nothing -> map rewriteInlineAsciiCache origBody
                Just sVar ->
                  let
                    used0 = Set.union (Set.fromFoldable paramNames) (allMentionedVars origBody)
                    lenVar = allocFreshOrDefault used0 ("__cu_len_" <> sVar)
                    ascVar = allocFreshOrDefault (Set.insert lenVar used0) ("__cu_asc_" <> sVar)
                    ascCheck = PhpBinOp "||"
                      (asciiCacheHit sVar)
                      (PhpNamedCall cuIsAsciiPrefixHelper [ PhpVar sVar, PhpVar lenVar ])
                    initStmts =
                      [ PhpAssign lenVar (PhpNamedCall "\\strlen" [ PhpVar sVar ])
                      , PhpAssign ascVar ascCheck
                      ]
                    rewrittenPrefix = map (rewriteLenExpr sVar lenVar ascVar) prefix
                    rewrittenTail = map (rewriteIndexedExpr sVar lenVar ascVar) tail
                  in
                    if any hasControlFlow prefix then
                      map rewriteInlineAsciiCache prefix <> initStmts <> [ lbl ] <> rewrittenTail
                    else
                      initStmts <> map rewriteInlineAsciiCache rewrittenPrefix <> [ lbl ] <>
                        rewrittenTail
            _ -> map rewriteInlineAsciiCache origBody

hasControlFlow :: PhpExpr -> Boolean
hasControlFlow = case _ of
  PhpIf _ _ _ -> true
  PhpWhile _ _ -> true
  PhpSwitch _ _ _ -> true
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpGoto _ -> true
  other -> any hasControlFlow (localChildren other)

isInvariantCharAtParam :: String -> Array PhpExpr -> Array PhpExpr -> Boolean
isInvariantCharAtParam sVar prefix tail =
  not (any (isAssignedIn sVar) prefix)
    && not (any (isAssignedIn sVar) tail)
    && any (usesCharAtOn sVar) tail

usesCharAtOn :: String -> PhpExpr -> Boolean
usesCharAtOn sVar = case _ of
  PhpNamedCall fn [ PhpVar v, idx ]
    | fn == cuCharAtHelper && v == sVar && isSimpleIndex idx -> true
  other -> any (usesCharAtOn sVar) (localChildren other)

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
  PhpNamedCall fn [ PhpVar v ] | fn == cuLengthHelper && v == sVar ->
    PhpTernary (PhpVar ascVar) (PhpVar lenVar) expr
  other -> mapChildren (rewriteLenExpr sVar lenVar ascVar) other

rewriteIndexedExpr :: String -> String -> String -> PhpExpr -> PhpExpr
rewriteIndexedExpr sVar lenVar ascVar expr = case expr of
  PhpFunction _ _ _ _ -> expr
  PhpCompactFunction _ _ _ _ -> expr
  PhpNamedCall fn [ PhpVar v, idx ]
    | fn == cuCharAtHelper && v == sVar && isSimpleIndex idx ->
        PhpTernary (PhpVar ascVar) (asciiCharAt (PhpVar sVar) (PhpVar lenVar) idx) expr
  PhpNamedCall fn [ PhpVar v, n ]
    | fn == cuDropHelper && v == sVar && isSimpleIndex n ->
        PhpTernary (PhpVar ascVar) (asciiDrop (PhpVar sVar) n) expr
  PhpNamedCall fn [ PhpVar v ] | fn == cuLengthHelper && v == sVar ->
    PhpTernary (PhpVar ascVar) (PhpVar lenVar) expr
  _ | Just { n, v } <- matchTakeCall expr, v == sVar, isSimpleIndex n ->
    PhpTernary (PhpVar ascVar) (asciiTake (PhpVar sVar) n) expr
  _ | Just { a, b, v } <- matchSliceCall expr, v == sVar, isSimpleIndex a, isSimpleIndex b ->
    rewriteSlice sVar (PhpVar ascVar) a b expr
  other -> mapChildren (rewriteIndexedExpr sVar lenVar ascVar) other

rewriteInlineAsciiCache :: PhpExpr -> PhpExpr
rewriteInlineAsciiCache expr = case expr of
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (map rewriteInlineAsciiCache body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (map rewriteInlineAsciiCache body)
  PhpNamedCall fn [ PhpVar v, idx ]
    | fn == cuCharAtHelper && isSimpleIndex idx ->
        let
          lenE = PhpNamedCall "\\strlen" [ PhpVar v ]
        in
          PhpTernary (asciiCacheHit v) (asciiCharAt (PhpVar v) lenE idx) expr
  PhpNamedCall fn [ PhpVar v, n ]
    | fn == cuDropHelper && isSimpleIndex n ->
        PhpTernary (asciiCacheHit v) (asciiDrop (PhpVar v) n) expr
  PhpNamedCall fn [ PhpVar v ] | fn == cuLengthHelper ->
    PhpTernary (asciiCacheHit v) (PhpNamedCall "\\strlen" [ PhpVar v ]) expr
  _ | Just { n, v } <- matchTakeCall expr, isSimpleIndex n ->
    PhpTernary (asciiCacheHit v) (asciiTake (PhpVar v) n) expr
  _ | Just { a, b, v } <- matchSliceCall expr, isSimpleIndex a, isSimpleIndex b ->
    rewriteSlice v (asciiCacheHit v) a b expr
  other -> mapChildren rewriteInlineAsciiCache other

hasRegexMatch :: PhpExpr -> Boolean
hasRegexMatch = case _ of
  PhpNamedCall fn _ | fn == regexMatchHelper -> true
  other -> any hasRegexMatch (children other)

asciiTake :: PhpExpr -> PhpExpr -> PhpExpr
asciiTake sExpr n =
  PhpTernary (PhpBinOp "<=" n (PhpInt 0)) (PhpString "")
    (PhpNamedCall "\\substr" [ sExpr, PhpInt 0, n ])

matchTakeCall :: PhpExpr -> Maybe { n :: PhpExpr, v :: String }
matchTakeCall expr = case expr of
  PhpDirectCall fn [ n, PhpVar v ] | fn == takeDirectFn -> Just { n, v }
  PhpCall _ _ -> case flattenCalls expr of
    Tuple (PhpGlobalVar (Just [ "Data", "String", "CodeUnits" ]) "take") [ n, PhpVar v ] ->
      Just { n, v }
    _ -> Nothing
  _ -> Nothing

asciiCharAt :: PhpExpr -> PhpExpr -> PhpExpr -> PhpExpr
asciiCharAt sExpr lenExpr idx =
  let
    inBounds = PhpBinOp "&&" (PhpBinOp ">=" idx (PhpInt 0)) (PhpBinOp "<" idx lenExpr)
  in
    PhpTernary inBounds (PhpArrayIndex sExpr idx) PhpNull

asciiDrop :: PhpExpr -> PhpExpr -> PhpExpr
asciiDrop sExpr n =
  PhpTernary (PhpBinOp "<=" n (PhpInt 0)) sExpr (PhpNamedCall "\\substr" [ sExpr, n ])

matchSliceCall :: PhpExpr -> Maybe { a :: PhpExpr, b :: PhpExpr, v :: String }
matchSliceCall expr = case expr of
  PhpDirectCall fn [ a, b, PhpVar v ] | fn == sliceDirectFn -> Just { a, b, v }
  PhpCall _ _ -> case flattenCalls expr of
    Tuple (PhpGlobalVar (Just [ "Data", "String", "CodeUnits" ]) "slice") [ a, b, PhpVar v ] ->
      Just { a, b, v }
    _ -> Nothing
  _ -> Nothing

rewriteSlice :: String -> PhpExpr -> PhpExpr -> PhpExpr -> PhpExpr -> PhpExpr
rewriteSlice sVar ascCond a b orig =
  let
    nonNegBoth = PhpBinOp "&&" (PhpBinOp ">=" a (PhpInt 0)) (PhpBinOp ">=" b (PhpInt 0))
    asciiSlice = PhpTernary nonNegBoth
      ( PhpTernary (PhpBinOp "<=" b a) (PhpString "")
          (PhpNamedCall "\\substr" [ PhpVar sVar, a, PhpBinOp "-" b a ])
      )
      orig
  in
    PhpTernary ascCond asciiSlice orig
