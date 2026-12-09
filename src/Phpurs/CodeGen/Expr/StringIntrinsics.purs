-- | Direct lowering for Data.String.{Regex, Common, CodePoints} intrinsics
-- | and algebraic fusion of `Data.Array.length (Data.String.Common.split ...)`.
module Phpurs.CodeGen.Expr.StringIntrinsics
  ( translateStringIntrinsic
  , tryTranslateSplitLength
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, flattenApp, translateValue)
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
    let
      resS = translateValue translate ctx nextId sArg
    in
      Just { stmts: resS.stmts, expr: PhpNamedCall "\\trim" [ resS.expr ], nextId: resS.nextId }
  "toLower", [ sArg ] ->
    let
      resS = translateValue translate ctx nextId sArg
    in
      Just
        { stmts: resS.stmts
        , expr: PhpNamedCall "\\mb_strtolower" [ resS.expr, PhpString "UTF-8" ]
        , nextId: resS.nextId
        }
  "toUpper", [ sArg ] ->
    let
      resS = translateValue translate ctx nextId sArg
    in
      Just
        { stmts: resS.stmts
        , expr: PhpNamedCall "\\mb_strtoupper" [ resS.expr, PhpString "UTF-8" ]
        , nextId: resS.nextId
        }
  _, _ -> Nothing

lowerSplit :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerSplit translate ctx nextId sepArg sArg =
  let
    resSep = translateValue translate ctx nextId sepArg
    bSep = bindSimple resSep.nextId "__sc_p_" resSep.expr
    resS = translateValue translate ctx bSep.nextId sArg
  in
    case bSep.ref of
      PhpString "" ->
        { stmts: resSep.stmts <> resS.stmts
        , expr: PhpNamedCall "\\str_split" [ resS.expr ]
        , nextId: resS.nextId
        }
      PhpString _ ->
        { stmts: resSep.stmts <> resS.stmts
        , expr: PhpNamedCall "\\explode" [ bSep.ref, resS.expr ]
        , nextId: resS.nextId
        }
      _ ->
        let
          bs = bindSimple resS.nextId "__sc_s_" resS.expr
        in
          { stmts: resSep.stmts <> bSep.stmts <> resS.stmts <> bs.stmts
          , expr: PhpTernary (PhpBinOp "===" bSep.ref (PhpString ""))
              (PhpNamedCall "\\str_split" [ bs.ref ])
              (PhpNamedCall "\\explode" [ bSep.ref, bs.ref ])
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
-- | equals `strlen($s)` when `$sep === ""` and `substr_count($s, $sep) + 1`
-- | otherwise, avoiding allocating the intermediate split array.
tryTranslateSplitLength
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
tryTranslateSplitLength translate ctx nextId expr
  | ctx.moduleName == "Data_String_Common" = Nothing
  | otherwise = case flattenApp expr of
      Tuple flatFn [ sepArg, sArg ]
        | Var (Qualified (Just (ModuleName "Data.String.Common")) (Ident "split")) <-
            peelExpr flatFn ->
            let
              resSep = translateValue translate ctx nextId sepArg
              bSep = bindSimple resSep.nextId "__sc_p_" resSep.expr
              resS = translateValue translate ctx bSep.nextId sArg
            in
              case bSep.ref of
                PhpString "" ->
                  Just
                    { stmts: resSep.stmts <> resS.stmts
                    , expr: PhpNamedCall "\\strlen" [ resS.expr ]
                    , nextId: resS.nextId
                    }
                PhpString _ ->
                  Just
                    { stmts: resSep.stmts <> resS.stmts
                    , expr: PhpBinOp "+"
                        (PhpNamedCall "\\substr_count" [ resS.expr, bSep.ref ])
                        (PhpInt 1)
                    , nextId: resS.nextId
                    }
                _ ->
                  let
                    bs = bindSimple resS.nextId "__sc_s_" resS.expr
                  in
                    Just
                      { stmts: resSep.stmts <> bSep.stmts <> resS.stmts <> bs.stmts
                      , expr: PhpTernary (PhpBinOp "===" bSep.ref (PhpString ""))
                          (PhpNamedCall "\\strlen" [ bs.ref ])
                          ( PhpBinOp "+"
                              (PhpNamedCall "\\substr_count" [ bs.ref, bSep.ref ])
                              (PhpInt 1)
                          )
                      , nextId: bs.nextId
                      }
      _ -> Nothing

-- | Raw 1-byte PHP literal `"\xed"`, the WTF-8 lead byte of isolated surrogates.
surrogateLeadByte :: PhpExpr
surrogateLeadByte = PhpRaw "\"\\xed\""

peelExpr :: TcoExpr -> BackendSyntax TcoExpr
peelExpr (TcoExpr _ s) = case s of
  Typed _ inner -> peelExpr inner
  TypeApp inner _ -> peelExpr inner
  other -> other

bindSimple :: Int -> String -> PhpExpr -> { stmts :: Array PhpExpr, ref :: PhpExpr, nextId :: Int }
bindSimple nid prefix e = case e of
  PhpVar _ -> { stmts: [], ref: e, nextId: nid }
  PhpInt _ -> { stmts: [], ref: e, nextId: nid }
  PhpNumber _ -> { stmts: [], ref: e, nextId: nid }
  PhpString _ -> { stmts: [], ref: e, nextId: nid }
  _ ->
    let
      v = prefix <> show nid
    in
      { stmts: [ PhpAssign v e ], ref: PhpVar v, nextId: nid + 1 }
