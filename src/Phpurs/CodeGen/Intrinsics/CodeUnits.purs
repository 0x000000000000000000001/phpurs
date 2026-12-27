-- | Direct lowering for `Data.String.CodeUnits` intrinsic calls.
module Phpurs.CodeGen.Intrinsics.CodeUnits
  ( translateCodeUnitsIntrinsic
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.String.CodeUnits as SCU
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Intrinsics.Common (bindSimple)
import Phpurs.CodeGen.TcoHelpers (exactGlobalFn, justClass, nothingInstance)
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
      "toCharArray", [ sArg ] -> Just (lowerToCharArray translate ctx nextId sArg)
      "singleton", [ cArg ] -> Just (translateValue translate ctx nextId cArg)
      "drop", [ nArg, sArg ] -> Just (lowerDrop translate ctx nextId nArg sArg)
      "uncons", [ sArg ] -> Just (lowerUncons translate ctx nextId sArg)
      _, _ -> Nothing

lowerLength :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerLength translate ctx nextId sArg =
  let
    resS = translateValue translate ctx nextId sArg
  in
    case resS.expr of
      PhpString s -> { stmts: resS.stmts, expr: PhpInt (SCU.length s), nextId: resS.nextId }
      _ ->
        { stmts: resS.stmts
        , expr: PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_length" [ resS.expr ]
        , nextId: resS.nextId
        }

lowerToCharArray :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerToCharArray translate ctx nextId sArg =
  let
    resS = translateValue translate ctx nextId sArg
    bs = bindSimple resS.nextId "__cu_ca_" resS.expr
    isAscii = PhpBinOp "==="
      (PhpNamedCall "\\preg_match" [ PhpString "/[\\x80-\\xff]/", bs.ref ])
      (PhpInt 0)
    fallback = PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_to_char_array" [ bs.ref ]
  in
    { stmts: resS.stmts <> bs.stmts
    , expr: PhpTernary (PhpBinOp "===" bs.ref (PhpString "")) (PhpArray [])
        (PhpTernary isAscii (PhpNamedCall "\\str_split" [ bs.ref ]) fallback)
    , nextId: bs.nextId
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
  in
    { stmts: resI.stmts <> bi.stmts <> resS.stmts
        <>
          [ PhpAssign chVar
              (PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_char_at" [ resS.expr, bi.ref ])
          ]
    , expr: PhpTernary (PhpBinOp "===" (PhpVar chVar) PhpNull) nothingInstance
        (PhpNew justClass [ PhpVar chVar ])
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
  in
    finishIndexSearch (resP.stmts <> bp.stmts <> resS.stmts) resS.nextId idxPrefix helper
      [ bp.ref, resS.expr ]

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
  in
    finishIndexSearch (resP.stmts <> bp.stmts <> resSt.stmts <> bst.stmts <> resS.stmts)
      resS.nextId
      idxPrefix
      helper
      [ bp.ref, bst.ref, resS.expr ]

finishIndexSearch
  :: Array PhpExpr -> Int -> String -> String -> Array PhpExpr -> TranslationResult
finishIndexSearch stmts nextId idxPrefix helper callArgs =
  let
    idxVar = idxPrefix <> show nextId
  in
    { stmts: stmts
        <> [ PhpAssign idxVar (PhpNamedCall ("\\Data\\String\\CodeUnits\\" <> helper) callArgs) ]
    , expr: PhpTernary (PhpBinOp "<" (PhpVar idxVar) (PhpInt 0)) nothingInstance
        (PhpNew justClass [ PhpVar idxVar ])
    , nextId: nextId + 1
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
    asciiJust = PhpNew justClass
      [ PhpAssocArray
          [ { key: "head", value: PhpArrayIndex bs.ref (PhpInt 0) }
          , { key: "tail", value: PhpNamedCall "\\substr" [ bs.ref, PhpInt 1 ] }
          ]
      ]
    fallback = PhpNamedCall (exactGlobalFn "Data.String.CodeUnits" "uncons") [ bs.ref ]
  in
    { stmts: resS.stmts <> bs.stmts
    , expr: PhpTernary
        (PhpBinOp "===" bs.ref (PhpString ""))
        nothingInstance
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
