-- | Direct lowering for `Data.String.Regex` intrinsics.
module Phpurs.CodeGen.Intrinsics.Regex
  ( translateRegexIntrinsic
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Intrinsics.Common (bindSimple)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

translateRegexIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateRegexIntrinsic translate ctx nextId fnName args = case fnName, args of
  "match", [ rArg, sArg ] ->
    Just
      ( lowerRegex2 translate ctx nextId rArg sArg
          (\r s -> PhpNamedCall "\\Data\\String\\Regex\\phpurs_regex_match" [ r, s ])
      )
  "search", [ rArg, sArg ] ->
    Just
      ( lowerRegex2 translate ctx nextId rArg sArg
          (\r s -> PhpNamedCall "\\Data\\String\\Regex\\phpurs_regex_search" [ r, s ])
      )
  "test", [ rArg, sArg ] ->
    Just
      ( lowerRegex2 translate ctx nextId rArg sArg
          ( \r s -> PhpBinOp "===" (PhpNamedCall "\\preg_match" [ PhpRecordAccess r "pcre", s ])
              (PhpInt 1)
          )
      )
  "replace'", [ rArg, fArg, sArg ] ->
    Just
      ( lowerRegex3 translate ctx nextId "__rx_f_" rArg fArg sArg
          (\r f s -> PhpNamedCall "\\Data\\String\\Regex\\phpurs_regex_replace_by" [ r, f, s ])
      )
  "replace", [ rArg, repArg, sArg ] ->
    Just
      ( lowerRegex3 translate ctx nextId "__rx_p_" rArg repArg sArg
          ( \r rep s ->
              PhpNamedCall "\\preg_replace"
                [ PhpRecordAccess r "pcre"
                , rep
                , s
                , PhpTernary (PhpRecordAccess r "isGlobal") (PhpInt (-1)) (PhpInt 1)
                ]
          )
      )
  _, _ -> Nothing

lowerRegex2
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> (PhpExpr -> PhpExpr -> PhpExpr)
  -> TranslationResult
lowerRegex2 translate ctx nextId rArg sArg mkExpr =
  let
    resR = translateValue translate ctx nextId rArg
    br = bindSimple resR.nextId "__rx_r_" resR.expr
    resS = translateValue translate ctx br.nextId sArg
  in
    { stmts: resR.stmts <> br.stmts <> resS.stmts
    , expr: mkExpr br.ref resS.expr
    , nextId: resS.nextId
    }

lowerRegex3
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> (PhpExpr -> PhpExpr -> PhpExpr -> PhpExpr)
  -> TranslationResult
lowerRegex3 translate ctx nextId midPrefix rArg midArg sArg mkExpr =
  let
    resR = translateValue translate ctx nextId rArg
    br = bindSimple resR.nextId "__rx_r_" resR.expr
    resM = translateValue translate ctx br.nextId midArg
    bm = bindSimple resM.nextId midPrefix resM.expr
    resS = translateValue translate ctx bm.nextId sArg
  in
    { stmts: resR.stmts <> br.stmts <> resM.stmts <> bm.stmts <> resS.stmts
    , expr: mkExpr br.ref bm.ref resS.expr
    , nextId: resS.nextId
    }
