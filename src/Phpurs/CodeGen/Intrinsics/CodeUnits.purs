-- | Direct lowering for `Data.String.CodeUnits` intrinsic calls.
module Phpurs.CodeGen.Intrinsics.CodeUnits
  ( translateCodeUnitsIntrinsic
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Intrinsics.Common (bindSimple)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

translateCodeUnitsIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
translateCodeUnitsIntrinsic translate ctx nextId fnName flatArgs
  | ctx.moduleName == "Data_String_CodeUnits" = Nothing
  | otherwise = case fnName, flatArgs of
      "countPrefix", [ pArg, sArg ] -> Just (lowerCountPrefix translate ctx nextId pArg sArg)
      "charAt", [ iArg, sArg ] -> Just (lowerCharAt translate ctx nextId iArg sArg)
      "indexOf", [ patArg, sArg ] ->
        Just (lowerIndexSearch2 translate ctx nextId "__cu_io_" "phpurs_cu_index_of" patArg sArg)
      "indexOf'", [ patArg, startArg, sArg ] ->
        Just
          ( lowerIndexSearch3 translate ctx nextId "__cu_io_" "phpurs_cu_index_of_at" patArg
              startArg
              sArg
          )
      "lastIndexOf", [ patArg, sArg ] ->
        Just
          (lowerIndexSearch2 translate ctx nextId "__cu_lio_" "phpurs_cu_last_index_of" patArg sArg)
      "lastIndexOf'", [ patArg, startArg, sArg ] ->
        Just
          ( lowerIndexSearch3 translate ctx nextId "__cu_lio_" "phpurs_cu_last_index_of_at" patArg
              startArg
              sArg
          )
      "length", [ sArg ] -> Just (lowerLength translate ctx nextId sArg)
      "singleton", [ cArg ] -> Just (translateValue translate ctx nextId cArg)
      "drop", [ nArg, sArg ] -> Just (lowerDrop translate ctx nextId nArg sArg)
      "uncons", [ sArg ] -> Just (lowerUncons translate ctx nextId sArg)
      _, _ -> Nothing

lowerLength :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerLength translate ctx nextId sArg =
  let
    resS = translateValue translate ctx nextId sArg
  in
    { stmts: resS.stmts
    , expr: PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_length" [ resS.expr ]
    , nextId: resS.nextId
    }

lowerCountPrefix
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerCountPrefix translate ctx nextId pArg sArg =
  let
    resP = translateValue translate ctx nextId pArg
    bp = bindSimple resP.nextId "__cu_cp_" resP.expr
    resS = translateValue translate ctx bp.nextId sArg
  in
    { stmts: resP.stmts <> bp.stmts <> resS.stmts
    , expr: PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_count_prefix" [ bp.ref, resS.expr ]
    , nextId: resS.nextId
    }

lowerCharAt :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerCharAt translate ctx nextId iArg sArg =
  let
    resI = translateValue translate ctx nextId iArg
    bi = bindSimple resI.nextId "__cu_i_" resI.expr
    resS = translateValue translate ctx bi.nextId sArg
    chVar = "__cu_ch_" <> show resS.nextId
    nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
  in
    { stmts: resI.stmts <> bi.stmts <> resS.stmts
        <>
          [ PhpAssign chVar
              (PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_char_at" [ resS.expr, bi.ref ])
          ]
    , expr: PhpTernary (PhpBinOp "===" (PhpVar chVar) PhpNull) nothingExpr
        (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar chVar ])
    , nextId: resS.nextId + 1
    }

lowerIndexSearch2
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerIndexSearch2 translate ctx nextId idxPrefix helper patArg sArg =
  let
    resP = translateValue translate ctx nextId patArg
    bp = bindSimple resP.nextId "__cu_p_" resP.expr
    resS = translateValue translate ctx bp.nextId sArg
    idxVar = idxPrefix <> show resS.nextId
    nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
  in
    { stmts: resP.stmts <> bp.stmts <> resS.stmts
        <>
          [ PhpAssign idxVar
              (PhpNamedCall ("\\Data\\String\\CodeUnits\\" <> helper) [ bp.ref, resS.expr ])
          ]
    , expr: PhpTernary (PhpBinOp "<" (PhpVar idxVar) (PhpInt 0)) nothingExpr
        (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar idxVar ])
    , nextId: resS.nextId + 1
    }

lowerIndexSearch3
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerIndexSearch3 translate ctx nextId idxPrefix helper patArg startArg sArg =
  let
    resP = translateValue translate ctx nextId patArg
    bp = bindSimple resP.nextId "__cu_p_" resP.expr
    resSt = translateValue translate ctx bp.nextId startArg
    bst = bindSimple resSt.nextId "__cu_st_" resSt.expr
    resS = translateValue translate ctx bst.nextId sArg
    idxVar = idxPrefix <> show resS.nextId
    nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
  in
    { stmts: resP.stmts <> bp.stmts <> resSt.stmts <> bst.stmts <> resS.stmts
        <>
          [ PhpAssign idxVar
              ( PhpNamedCall ("\\Data\\String\\CodeUnits\\" <> helper)
                  [ bp.ref, bst.ref, resS.expr ]
              )
          ]
    , expr: PhpTernary (PhpBinOp "<" (PhpVar idxVar) (PhpInt 0)) nothingExpr
        (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar idxVar ])
    , nextId: resS.nextId + 1
    }

lowerDrop :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerDrop translate ctx nextId nArg sArg =
  let
    resN = translateValue translate ctx nextId nArg
    bn = bindSimple resN.nextId "__cu_n_" resN.expr
    resS = translateValue translate ctx bn.nextId sArg
  in
    { stmts: resN.stmts <> bn.stmts <> resS.stmts
    , expr: PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_drop" [ resS.expr, bn.ref ]
    , nextId: resS.nextId
    }

lowerUncons :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerUncons translate ctx nextId sArg =
  let
    resS = translateValue translate ctx nextId sArg
    bs = bindSimple resS.nextId "__cu_s_" resS.expr
    nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
    asciiJust = PhpNew "\\Data\\Maybe\\Data_Maybe_Just"
      [ PhpAssocArray
          [ { key: "head", value: PhpArrayIndex bs.ref (PhpInt 0) }
          , { key: "tail", value: PhpNamedCall "\\substr" [ bs.ref, PhpInt 1 ] }
          ]
      ]
    fallback = PhpNamedCall
      "\\Data\\String\\CodeUnits\\majData_majString_majCodemajUnits_uncons__phpurs_exact"
      [ bs.ref ]
  in
    { stmts: resS.stmts <> bs.stmts
    , expr: PhpTernary
        (PhpBinOp "===" bs.ref (PhpString ""))
        nothingExpr
        ( PhpTernary
            ( PhpBinOp "<"
                (PhpNamedCall "\\ord" [ PhpArrayIndex bs.ref (PhpInt 0) ])
                (PhpInt Budget.asciiLimit)
            )
            asciiJust
            fallback
        )
    , nextId: bs.nextId
    }
