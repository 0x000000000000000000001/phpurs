-- | Direct lowering for `Data.String.{Common, CodePoints}` (and dispatch to
-- | `Data.String.Regex`) plus algebraic fusion of `length (split sep s)`.
module Phpurs.CodeGen.Intrinsics.Strings
  ( translateStringIntrinsic
  , tryTranslateSplitLength
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Intrinsics.Common (bindSimple)
import Phpurs.CodeGen.Intrinsics.Regex (translateRegexIntrinsic)
import Phpurs.CodeGen.TcoHelpers (flattenApp, peelType)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translateStringIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
translateStringIntrinsic translate ctx nextId modName fnName flatArgs =
  case modName of
    "Data.String.Regex" | ctx.moduleName /= "Data_String_Regex" ->
      translateRegexIntrinsic translate ctx nextId fnName flatArgs
    "Data.String.Common" | ctx.moduleName /= "Data_String_Common" ->
      translateCommonIntrinsic translate ctx nextId fnName flatArgs
    "Data.String.CodePoints" | ctx.moduleName /= "Data_String_CodePoints" ->
      translateCodePointsIntrinsic translate ctx nextId fnName flatArgs
    _ -> Nothing

translateCommonIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateCommonIntrinsic translate ctx nextId fnName args = case fnName, args of
  "split", [ sepArg, sArg ] -> Just (lowerSplit translate ctx nextId sepArg sArg)
  "replaceAll", [ patArg, repArg, sArg ] ->
    let
      resP = translateValue translate ctx nextId patArg
      bp = bindSimple resP.nextId "__sc_p_" resP.expr
      resRep = translateValue translate ctx bp.nextId repArg
      brep = bindSimple resRep.nextId "__sc_r_" resRep.expr
      resS = translateValue translate ctx brep.nextId sArg
    in
      Just
        { stmts: resP.stmts <> bp.stmts <> resRep.stmts <> brep.stmts <> resS.stmts
        , expr: PhpNamedCall "\\str_replace" [ bp.ref, brep.ref, resS.expr ]
        , nextId: resS.nextId
        }
  "replace", [ patArg, repArg, sArg ] ->
    Just (lowerReplaceFirst translate ctx nextId patArg repArg sArg)
  "joinWith", [ sepArg, xsArg ] ->
    let
      resSep = translateValue translate ctx nextId sepArg
      bSep = bindSimple resSep.nextId "__sc_j_" resSep.expr
      resXs = translateValue translate ctx bSep.nextId xsArg
    in
      Just
        { stmts: resSep.stmts <> bSep.stmts <> resXs.stmts
        , expr: PhpNamedCall "\\implode" [ bSep.ref, resXs.expr ]
        , nextId: resXs.nextId
        }
  "trim", [ sArg ] ->
    Just
      ( lowerUnaryString translate ctx nextId sArg
          (\s -> PhpNamedCall "\\preg_replace" [ ecmascriptTrimPattern, PhpString "", s ])
      )
  "toLower", [ sArg ] ->
    Just
      ( lowerUnaryString translate ctx nextId sArg
          (\s -> PhpNamedCall "\\mb_strtolower" [ s, PhpString "UTF-8" ])
      )
  "toUpper", [ sArg ] ->
    Just
      ( lowerUnaryString translate ctx nextId sArg
          (\s -> PhpNamedCall "\\mb_strtoupper" [ s, PhpString "UTF-8" ])
      )
  _, _ -> Nothing

lowerUnaryString
  :: Translate -> TranslationContext -> Int -> TcoExpr -> (PhpExpr -> PhpExpr) -> TranslationResult
lowerUnaryString translate ctx nextId sArg mkExpr =
  let
    resS = translateValue translate ctx nextId sArg
  in
    { stmts: resS.stmts, expr: mkExpr resS.expr, nextId: resS.nextId }

lowerSplit :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerSplit translate ctx nextId sepArg sArg =
  lowerSplitDispatch translate ctx nextId sepArg sArg
    (\s -> PhpCall (PhpGlobalVar (Just [ "Data", "String", "Common" ]) "split") [ PhpString "", s ])
    (\sep s -> PhpNamedCall "\\explode" [ sep, s ])

lowerSplitDispatch
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> (PhpExpr -> PhpExpr)
  -> (PhpExpr -> PhpExpr -> PhpExpr)
  -> TranslationResult
lowerSplitDispatch translate ctx nextId sepArg sArg onEmpty onNonEmpty =
  let
    resSep = translateValue translate ctx nextId sepArg
    bSep = bindSimple resSep.nextId "__sc_p_" resSep.expr
    resS = translateValue translate ctx bSep.nextId sArg
  in
    case bSep.ref of
      PhpString "" ->
        { stmts: resSep.stmts <> resS.stmts, expr: onEmpty resS.expr, nextId: resS.nextId }
      PhpString _ ->
        { stmts: resSep.stmts <> resS.stmts
        , expr: onNonEmpty bSep.ref resS.expr
        , nextId: resS.nextId
        }
      _ ->
        let
          bs = bindSimple resS.nextId "__sc_s_" resS.expr
        in
          { stmts: resSep.stmts <> bSep.stmts <> resS.stmts <> bs.stmts
          , expr: PhpTernary (PhpBinOp "===" bSep.ref (PhpString ""))
              (onEmpty bs.ref)
              (onNonEmpty bSep.ref bs.ref)
          , nextId: bs.nextId
          }

lowerReplaceFirst
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerReplaceFirst translate ctx nextId patArg repArg sArg =
  let
    resP = translateValue translate ctx nextId patArg
    bp = bindSimple resP.nextId "__sc_p_" resP.expr
    resRep = translateValue translate ctx bp.nextId repArg
    brep = bindSimple resRep.nextId "__sc_r_" resRep.expr
    resS = translateValue translate ctx brep.nextId sArg
    bs = bindSimple resS.nextId "__sc_s_" resS.expr
    posVar = "__sc_pos_" <> show bs.nextId
  in
    { stmts: resP.stmts <> bp.stmts <> resRep.stmts <> brep.stmts <> resS.stmts <> bs.stmts
        <> [ PhpAssign posVar (PhpNamedCall "\\strpos" [ bs.ref, bp.ref ]) ]
    , expr: PhpTernary (PhpBinOp "!==" (PhpVar posVar) (PhpBoolean false))
        ( PhpNamedCall "\\substr_replace"
            [ bs.ref, brep.ref, PhpVar posVar, PhpNamedCall "\\strlen" [ bp.ref ] ]
        )
        bs.ref
    , nextId: bs.nextId + 1
    }

translateCodePointsIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateCodePointsIntrinsic translate ctx nextId fnName args = case fnName, args of
  "take", [ nArg, sArg ] -> Just (lowerCodePointsTake translate ctx nextId nArg sArg)
  "length", [ sArg ] -> Just (lowerCodePointsLength translate ctx nextId sArg)
  _, _ -> Nothing

-- | Lower `Data.String.CodePoints.take n s` without closure allocation.
-- | Fast paths: n <= 0 or empty string, n >= byte length, O(n) ASCII prefix
-- | check via `mb_check_encoding`, valid UTF-8 via `mb_substr`, and exact
-- | fallback to `Data.String.CodePoints.take` for isolated WTF-8 surrogates.
lowerCodePointsTake
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerCodePointsTake translate ctx nextId nArg sArg =
  let
    resN = translateValue translate ctx nextId nArg
    bn = bindSimple resN.nextId "__cp_n_" resN.expr
    resS = translateValue translate ctx bn.nextId sArg
  in
    case bn.ref of
      PhpInt n | n <= 0 ->
        { stmts: resN.stmts <> resS.stmts, expr: PhpString "", nextId: resS.nextId }
      _ ->
        let
          bs = bindSimple resS.nextId "__cp_s_" resS.expr
          uid = bs.nextId
          resVar = "__cp_r_" <> show uid
          prefVar = "__cp_p_" <> show uid
          nonEmptyCond = case bn.ref of
            PhpInt _ -> PhpBinOp "!==" bs.ref (PhpString "")
            _ -> PhpBinOp "&&" (PhpBinOp ">" bn.ref (PhpInt 0))
              (PhpBinOp "!==" bs.ref (PhpString ""))
          noSurrogate = PhpBinOp "===" (PhpNamedCall "\\strpos" [ bs.ref, surrogateLeadByte ])
            (PhpBoolean false)
          fallback = PhpCall
            (PhpCall (PhpGlobalVar (Just [ "Data", "String", "CodePoints" ]) "take") [ bn.ref ])
            [ bs.ref ]
          utf8Expr = PhpTernary noSurrogate
            (PhpNamedCall "\\mb_substr" [ bs.ref, PhpInt 0, bn.ref, PhpString "UTF-8" ])
            fallback
          takeBranch = PhpIf (PhpBinOp ">=" bn.ref (PhpNamedCall "\\strlen" [ bs.ref ]))
            [ PhpAssign resVar bs.ref ]
            [ PhpAssign prefVar (PhpNamedCall "\\substr" [ bs.ref, PhpInt 0, bn.ref ])
            , PhpAssign resVar
                ( PhpTernary
                    (PhpNamedCall "\\mb_check_encoding" [ PhpVar prefVar, PhpString "ASCII" ])
                    (PhpVar prefVar)
                    utf8Expr
                )
            ]
        in
          { stmts: resN.stmts <> bn.stmts <> resS.stmts <> bs.stmts
              <> [ PhpAssign resVar (PhpString ""), PhpIf nonEmptyCond [ takeBranch ] [] ]
          , expr: PhpVar resVar
          , nextId: uid + 1
          }

lowerCodePointsLength :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerCodePointsLength translate ctx nextId sArg =
  let
    resS = translateValue translate ctx nextId sArg
    bs = bindSimple resS.nextId "__cp_s_" resS.expr
    isAscii = PhpNamedCall "\\mb_check_encoding" [ bs.ref, PhpString "ASCII" ]
    isValidUtf8 = PhpBinOp "&&"
      (PhpBinOp "===" (PhpNamedCall "\\strpos" [ bs.ref, surrogateLeadByte ]) (PhpBoolean false))
      (PhpNamedCall "\\mb_check_encoding" [ bs.ref, PhpString "UTF-8" ])
    fallback = PhpCall (PhpGlobalVar (Just [ "Data", "String", "CodePoints" ]) "length") [ bs.ref ]
  in
    { stmts: resS.stmts <> bs.stmts
    , expr: PhpTernary isAscii
        (PhpNamedCall "\\strlen" [ bs.ref ])
        (PhpTernary isValidUtf8 (PhpNamedCall "\\mb_strlen" [ bs.ref, PhpString "UTF-8" ]) fallback)
    , nextId: bs.nextId
    }

-- | Algebraic fusion: `Data.Array.length (Data.String.Common.split sep s)`
-- | equals `strlen($s)` for ASCII strings when `$sep === ""` (falling back to
-- | `count(split "" $s)` for non-ASCII UTF-16 code-unit fidelity) and
-- | `substr_count($s, $sep) + 1` for non-empty separators.
tryTranslateSplitLength
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
tryTranslateSplitLength translate ctx nextId expr
  | ctx.moduleName == "Data_String_Common" = Nothing
  | otherwise = case flattenApp expr of
      Tuple flatFn [ sepArg, sArg ]
        | TcoExpr _ (Var (Qualified (Just (ModuleName "Data.String.Common")) (Ident "split"))) <-
            peelType flatFn ->
            Just
              ( lowerSplitDispatch translate ctx nextId sepArg sArg
                  ( \s -> PhpTernary (PhpNamedCall "\\mb_check_encoding" [ s, PhpString "ASCII" ])
                      (PhpNamedCall "\\strlen" [ s ])
                      ( PhpNamedCall "\\count"
                          [ PhpCall (PhpGlobalVar (Just [ "Data", "String", "Common" ]) "split")
                              [ PhpString "", s ]
                          ]
                      )
                  )
                  (\sep s -> PhpBinOp "+" (PhpNamedCall "\\substr_count" [ s, sep ]) (PhpInt 1))
              )
      _ -> Nothing

-- | Raw 1-byte PHP literal `"\xed"`, the WTF-8 lead byte of isolated surrogates.
surrogateLeadByte :: PhpExpr
surrogateLeadByte = PhpRaw "\"\\xed\""

-- | Byte-level PCRE2 pattern matching all 25 ECMAScript `WhiteSpace` and
-- | `LineTerminator` code points (excluding NUL and safe on WTF-8 surrogates).
-- | Uses possessive quantifiers (`++`) to avoid PCRE2 JIT stack exhaustion on
-- | long whitespace runs, `(*SKIP)(*FAIL)` so interior whitespace runs scan in
-- | linear time, and `/D` so `$` matches only at end-of-string.
ecmascriptTrimPattern :: PhpExpr
ecmascriptTrimPattern =
  PhpRaw
    "'/^(?:[\\x09-\\x0D\\x20]++|\\xC2\\xA0|\\xE1\\x9A\\x80|\\xE2\\x80[\\x80-\\x8A\\xA8\\xA9\\xAF]|\\xE2\\x81\\x9F|\\xE3\\x80\\x80|\\xEF\\xBB\\xBF)++|(?:[\\x09-\\x0D\\x20]++|\\xC2\\xA0|\\xE1\\x9A\\x80|\\xE2\\x80[\\x80-\\x8A\\xA8\\xA9\\xAF]|\\xE2\\x81\\x9F|\\xE3\\x80\\x80|\\xEF\\xBB\\xBF)++(?:$|(*SKIP)(*FAIL))/D'"
