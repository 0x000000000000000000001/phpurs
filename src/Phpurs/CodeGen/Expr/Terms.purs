-- | Expression-shaped translation rules: literals, variables, calls and
-- | closures.
module Phpurs.CodeGen.Expr.Terms
  ( translateAbs
  , translateAccessor
  , translateApp
  , translateLit
  , translateLocal
  , translateUncurriedAbs
  , translateUncurriedApp
  , translateUncurriedEffectAbs
  , translateUncurriedEffectApp
  , translateVar
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.ArrayLoops (translateArrayLoopCall)
import Phpurs.CodeGen.Expr.EffectLoops (translateEffectLoopCall)
import Phpurs.CodeGen.Expr.PureLoops (translatePureRecCall)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , closureCaptures
  , flattenApp
  , renameLocal
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Tco (findTailTarget, translateTailJump)
import Phpurs.CodeGen.Types (extractFuncType, getRetType, zipArgsWithTypes)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendSyntax(..)
  , Level
  )

translateLit :: Translate -> TranslationContext -> Int -> Literal TcoExpr -> TranslationResult
translateLit translate ctx nextId lit =
  case lit of
    LitInt i -> { stmts: [], expr: PhpInt i, nextId }
    LitNumber n -> { stmts: [], expr: PhpNumber n, nextId }
    LitString s -> { stmts: [], expr: PhpString s, nextId }
    LitChar c ->
      { stmts: [], expr: PhpString (String.singleton (String.codePointFromChar c)), nextId }
    LitBoolean b -> { stmts: [], expr: PhpBoolean b, nextId }
    LitArray arr ->
      let
        result = translateValues translate ctx nextId arr
      in
        { stmts: result.stmts, expr: PhpArray result.exprs, nextId: result.nextId }
    LitRecord rec ->
      let
        acc = foldl
          ( \a (Prop key val@(TcoExpr _ _)) ->
              let
                res = translateValue translate ctx a.nextId val
              in
                { stmts: a.stmts <> res.stmts
                , exprs: Array.snoc a.exprs { key, value: res.expr }
                , nextId: res.nextId
                }
          )
          { stmts: [], exprs: [], nextId }
          rec
      in
        { stmts: acc.stmts, expr: PhpAssocArray acc.exprs, nextId: acc.nextId }

translateVar :: Translate -> Int -> Maybe ModuleName -> String -> TranslationResult
translateVar _translate nextId moduleName name =
  { stmts: []
  , expr: PhpGlobalVar (map (\(ModuleName m) -> String.split (Pattern ".") m) moduleName) name
  , nextId
  }

translateLocal
  :: Translate -> TranslationContext -> Int -> Maybe Ident -> Level -> TranslationResult
translateLocal _translate ctx nextId ident level =
  { stmts: [], expr: PhpVar (renameLocal ctx (localId ident level)), nextId }

translateApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> NEA.NonEmptyArray TcoExpr
  -> TranslationResult
translateApp translate ctx nextId tcoExpr fn args =
  let
    Tuple flatFn flatArgs = flattenApp tcoExpr
    tailTarget = case flatFn of
      TcoExpr _ (Local ident level) ->
        findTailTarget ctx (renameLocal ctx (localId ident level))
      TcoExpr _ (Var (Qualified mbMod (Ident name))) ->
        let
          fullName =
            fromMaybe ""
              ( map (\(ModuleName m) -> String.joinWith "_" (String.split (Pattern ".") m) <> "_")
                  mbMod
              ) <> name
        in
          findTailTarget ctx fullName
      _ -> Nothing
  in
    case tailTarget of
      Just loop | Array.length flatArgs == Array.length loop.params ->
        translateTailJump loop (translateValues translate ctx nextId flatArgs)
      _ -> case translateEffectLoopCall translate ctx nextId tcoExpr of
        Just lowered -> lowered
        Nothing -> case translatePureRecCall translate ctx nextId tcoExpr of
          Just lowered -> lowered
          Nothing -> case translateArrayLoopCall translate ctx nextId tcoExpr of
            Just lowered -> lowered
            Nothing -> case translatePrimitiveIntrinsic translate ctx nextId flatFn flatArgs of
              Just intrinsic -> intrinsic
              Nothing ->
                let
                  resFn = translateValue translate ctx nextId fn
                  resArgs = translateValues translate ctx resFn.nextId (toArray args)
                  curriedCall = foldl (\acc expr -> PhpCall acc [ expr ]) resFn.expr resArgs.exprs
                in
                  { stmts: resFn.stmts <> resArgs.stmts, expr: curriedCall, nextId: resArgs.nextId }

translatePrimitiveIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translatePrimitiveIntrinsic translate ctx nextId flatFn flatArgs = case peelExpr flatFn of
  Var (Qualified (Just (ModuleName modName)) (Ident fnName)) ->
    case modName, fnName, flatArgs of
      "Data.Ord", name, [ lt, eq, gt, x, y ] | isPrimOrdImpl name ->
        translatePrimOrdImpl translate ctx nextId name lt eq gt x y
      "Data.Enum", "toCharCode", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
          bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
          b0Var = "__b0_" <> show bindArg.nextId
          fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_tomajCharmajCode__phpurs_exact"
            [ bindArg.ref ]
        in
          Just
            { stmts: resArg.stmts <> bindArg.stmts
                <>
                  [ PhpAssign b0Var (PhpNamedCall "\\ord" [ PhpArrayIndex bindArg.ref (PhpInt 0) ])
                  ]
            , expr: PhpTernary (PhpBinOp "<" (PhpVar b0Var) (PhpInt Budget.asciiLimit))
                (PhpVar b0Var)
                fallback
            , nextId: bindArg.nextId + 1
            }
      "Data.Enum", "fromCharCode", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
          bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
          inAscii = PhpBinOp "&&"
            (PhpBinOp ">=" bindArg.ref (PhpInt 0))
            (PhpBinOp "<" bindArg.ref (PhpInt Budget.asciiLimit))
          fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_frommajCharmajCode__phpurs_exact"
            [ bindArg.ref ]
        in
          Just
            { stmts: resArg.stmts <> bindArg.stmts
            , expr: PhpTernary inAscii (PhpNamedCall "\\chr" [ bindArg.ref ]) fallback
            , nextId: bindArg.nextId
            }
      "Data.Enum", "charToEnum", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
          bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
          inAscii = PhpBinOp "&&"
            (PhpBinOp ">=" bindArg.ref (PhpInt 0))
            (PhpBinOp "<" bindArg.ref (PhpInt Budget.asciiLimit))
          justAscii = PhpNew "\\Data\\Maybe\\Data_Maybe_Just"
            [ PhpNamedCall "\\chr" [ bindArg.ref ] ]
          fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_charmajTomajEnum__phpurs_exact"
            [ bindArg.ref ]
        in
          Just
            { stmts: resArg.stmts <> bindArg.stmts
            , expr: PhpTernary inAscii justAscii fallback
            , nextId: bindArg.nextId
            }
      "Data.Tuple", "Tuple", [ aArg, bArg ] | ctx.moduleName /= "Data_Tuple" ->
        let
          res = translateValues translate ctx nextId [ aArg, bArg ]
        in
          Just
            { stmts: res.stmts
            , expr: PhpNew "\\Data\\Tuple\\Data_Tuple_Tuple" res.exprs
            , nextId: res.nextId
            }
      "Data.List.Types", "Cons", [ aArg, bArg ] | ctx.moduleName /= "Data_List_Types" ->
        let
          res = translateValues translate ctx nextId [ aArg, bArg ]
        in
          Just
            { stmts: res.stmts
            , expr: PhpNew "\\Data\\List\\Types\\Data_List_Types_Cons" res.exprs
            , nextId: res.nextId
            }
      "Data.Maybe", "Just", [ aArg ] | ctx.moduleName /= "Data_Maybe" ->
        let
          res = translateValue translate ctx nextId aArg
        in
          Just
            { stmts: res.stmts
            , expr: PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ res.expr ]
            , nextId: res.nextId
            }
      "Data.Either", "Left", [ aArg ] | ctx.moduleName /= "Data_Either" ->
        let
          res = translateValue translate ctx nextId aArg
        in
          Just
            { stmts: res.stmts
            , expr: PhpNew "\\Data\\Either\\Data_Either_Left" [ res.expr ]
            , nextId: res.nextId
            }
      "Data.Either", "Right", [ aArg ] | ctx.moduleName /= "Data_Either" ->
        let
          res = translateValue translate ctx nextId aArg
        in
          Just
            { stmts: res.stmts
            , expr: PhpNew "\\Data\\Either\\Data_Either_Right" [ res.expr ]
            , nextId: res.nextId
            }
      "Data.Show", "showIntImpl", [ arg ] | ctx.moduleName /= "Data_Show" ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpUnaryOp "(string)" resArg.expr
            , nextId: resArg.nextId
            }
      "Data.Show", "showStringImpl", [ arg ] | ctx.moduleName /= "Data_Show" ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\json_encode" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.Show", "showCharImpl", [ arg ] | ctx.moduleName /= "Data_Show" ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpBinOp "." (PhpBinOp "." (PhpString "'") resArg.expr) (PhpString "'")
            , nextId: resArg.nextId
            }
      "Data.Array.NonEmpty", "head", [ arg ] | ctx.moduleName /= "Data_Array_NonEmpty" ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpArrayIndex resArg.expr (PhpInt 0)
            , nextId: resArg.nextId
            }
      "Data.Array.NonEmpty", "toArray", [ arg ] | ctx.moduleName /= "Data_Array_NonEmpty" ->
        Just (translateValue translate ctx nextId arg)
      "Data.Array.NonEmpty", "length", [ arg ] | ctx.moduleName /= "Data_Array_NonEmpty" ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\count" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.String.Regex", "match", [ rArg, sArg ] | ctx.moduleName /= "Data_String_Regex" ->
        let
          resR = translateValue translate ctx nextId rArg
          br = bindSimple resR.nextId "__rx_r_" resR.expr
          resS = translateValue translate ctx br.nextId sArg
        in
          Just
            { stmts: resR.stmts <> br.stmts <> resS.stmts
            , expr: PhpNamedCall "\\Data\\String\\Regex\\phpurs_regex_match" [ br.ref, resS.expr ]
            , nextId: resS.nextId
            }
      "Data.String.Regex", "replace'", [ rArg, fArg, sArg ]
        | ctx.moduleName /= "Data_String_Regex" ->
            let
              resR = translateValue translate ctx nextId rArg
              br = bindSimple resR.nextId "__rx_r_" resR.expr
              resF = translateValue translate ctx br.nextId fArg
              bf = bindSimple resF.nextId "__rx_f_" resF.expr
              resS = translateValue translate ctx bf.nextId sArg
            in
              Just
                { stmts: resR.stmts <> br.stmts <> resF.stmts <> bf.stmts <> resS.stmts
                , expr: PhpNamedCall "\\Data\\String\\Regex\\phpurs_regex_replace_by"
                    [ br.ref, bf.ref, resS.expr ]
                , nextId: resS.nextId
                }
      "Data.String.Regex", "replace", [ rArg, repArg, sArg ]
        | ctx.moduleName /= "Data_String_Regex" ->
            let
              resR = translateValue translate ctx nextId rArg
              br = bindSimple resR.nextId "__rx_r_" resR.expr
              resRep = translateValue translate ctx br.nextId repArg
              brep = bindSimple resRep.nextId "__rx_p_" resRep.expr
              resS = translateValue translate ctx brep.nextId sArg
            in
              Just
                { stmts: resR.stmts <> br.stmts <> resRep.stmts <> brep.stmts <> resS.stmts
                , expr: PhpNamedCall "\\Data\\String\\Regex\\phpurs_regex_replace"
                    [ br.ref, brep.ref, resS.expr ]
                , nextId: resS.nextId
                }
      "Data.String.Regex", "test", [ rArg, sArg ] | ctx.moduleName /= "Data_String_Regex" ->
        let
          resR = translateValue translate ctx nextId rArg
          br = bindSimple resR.nextId "__rx_r_" resR.expr
          resS = translateValue translate ctx br.nextId sArg
        in
          Just
            { stmts: resR.stmts <> br.stmts <> resS.stmts
            , expr: PhpBinOp "==="
                (PhpNamedCall "\\preg_match" [ PhpRecordAccess br.ref "pcre", resS.expr ])
                (PhpInt 1)
            , nextId: resS.nextId
            }
      "Data.String.Regex", "search", [ rArg, sArg ] | ctx.moduleName /= "Data_String_Regex" ->
        let
          resR = translateValue translate ctx nextId rArg
          br = bindSimple resR.nextId "__rx_r_" resR.expr
          resS = translateValue translate ctx br.nextId sArg
        in
          Just
            { stmts: resR.stmts <> br.stmts <> resS.stmts
            , expr: PhpNamedCall "\\Data\\String\\Regex\\phpurs_regex_search" [ br.ref, resS.expr ]
            , nextId: resS.nextId
            }
      "Data.Int", "toNumber", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\floatval" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.Int", "fromString", [ arg ] | ctx.moduleName /= "Data_Int" ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\Data\\Int\\phpurs_int_from_string_10" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.Number", "fromString", [ arg ] | ctx.moduleName /= "Data_Number" ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\Data\\Number\\phpurs_number_from_string" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.String.CodeUnits", "countPrefix", [ pArg, sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resP = translateValue translate ctx nextId pArg
              bp = bindSimple resP.nextId "__cu_cp_" resP.expr
              resS = translateValue translate ctx bp.nextId sArg
            in
              Just
                { stmts: resP.stmts <> bp.stmts <> resS.stmts
                , expr: PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_count_prefix"
                    [ bp.ref, resS.expr ]
                , nextId: resS.nextId
                }
      "Data.String.CodeUnits", "charAt", [ iArg, sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resI = translateValue translate ctx nextId iArg
              bi = bindSimple resI.nextId "__cu_i_" resI.expr
              resS = translateValue translate ctx bi.nextId sArg
              chVar = "__cu_ch_" <> show resS.nextId
              nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
            in
              Just
                { stmts: resI.stmts <> bi.stmts <> resS.stmts
                    <>
                      [ PhpAssign chVar
                          ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_char_at"
                              [ resS.expr, bi.ref ]
                          )
                      ]
                , expr: PhpTernary (PhpBinOp "===" (PhpVar chVar) PhpNull) nothingExpr
                    (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar chVar ])
                , nextId: resS.nextId + 1
                }
      "Data.String.CodeUnits", "indexOf", [ patArg, sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resP = translateValue translate ctx nextId patArg
              bp = bindSimple resP.nextId "__cu_p_" resP.expr
              resS = translateValue translate ctx bp.nextId sArg
              idxVar = "__cu_io_" <> show resS.nextId
              nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
            in
              Just
                { stmts: resP.stmts <> bp.stmts <> resS.stmts
                    <>
                      [ PhpAssign idxVar
                          ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_index_of"
                              [ bp.ref, resS.expr ]
                          )
                      ]
                , expr: PhpTernary (PhpBinOp "<" (PhpVar idxVar) (PhpInt 0)) nothingExpr
                    (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar idxVar ])
                , nextId: resS.nextId + 1
                }
      "Data.String.CodeUnits", "indexOf'", [ patArg, startArg, sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resP = translateValue translate ctx nextId patArg
              bp = bindSimple resP.nextId "__cu_p_" resP.expr
              resSt = translateValue translate ctx bp.nextId startArg
              bst = bindSimple resSt.nextId "__cu_st_" resSt.expr
              resS = translateValue translate ctx bst.nextId sArg
              idxVar = "__cu_io_" <> show resS.nextId
              nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
            in
              Just
                { stmts: resP.stmts <> bp.stmts <> resSt.stmts <> bst.stmts <> resS.stmts
                    <>
                      [ PhpAssign idxVar
                          ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_index_of_at"
                              [ bp.ref, bst.ref, resS.expr ]
                          )
                      ]
                , expr: PhpTernary (PhpBinOp "<" (PhpVar idxVar) (PhpInt 0)) nothingExpr
                    (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar idxVar ])
                , nextId: resS.nextId + 1
                }
      "Data.String.CodeUnits", "lastIndexOf", [ patArg, sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resP = translateValue translate ctx nextId patArg
              bp = bindSimple resP.nextId "__cu_p_" resP.expr
              resS = translateValue translate ctx bp.nextId sArg
              idxVar = "__cu_lio_" <> show resS.nextId
              nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
            in
              Just
                { stmts: resP.stmts <> bp.stmts <> resS.stmts
                    <>
                      [ PhpAssign idxVar
                          ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_last_index_of"
                              [ bp.ref, resS.expr ]
                          )
                      ]
                , expr: PhpTernary (PhpBinOp "<" (PhpVar idxVar) (PhpInt 0)) nothingExpr
                    (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar idxVar ])
                , nextId: resS.nextId + 1
                }
      "Data.String.CodeUnits", "lastIndexOf'", [ patArg, startArg, sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resP = translateValue translate ctx nextId patArg
              bp = bindSimple resP.nextId "__cu_p_" resP.expr
              resSt = translateValue translate ctx bp.nextId startArg
              bst = bindSimple resSt.nextId "__cu_st_" resSt.expr
              resS = translateValue translate ctx bst.nextId sArg
              idxVar = "__cu_lio_" <> show resS.nextId
              nothingExpr = PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance"
            in
              Just
                { stmts: resP.stmts <> bp.stmts <> resSt.stmts <> bst.stmts <> resS.stmts
                    <>
                      [ PhpAssign idxVar
                          ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_last_index_of_at"
                              [ bp.ref, bst.ref, resS.expr ]
                          )
                      ]
                , expr: PhpTernary (PhpBinOp "<" (PhpVar idxVar) (PhpInt 0)) nothingExpr
                    (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpVar idxVar ])
                , nextId: resS.nextId + 1
                }
      "Data.String.CodeUnits", "length", [ sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resS = translateValue translate ctx nextId sArg
            in
              Just
                { stmts: resS.stmts
                , expr: PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_length" [ resS.expr ]
                , nextId: resS.nextId
                }
      "Data.String.CodeUnits", "drop", [ nArg, sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
            let
              resN = translateValue translate ctx nextId nArg
              bn = bindSimple resN.nextId "__cu_n_" resN.expr
              resS = translateValue translate ctx bn.nextId sArg
            in
              Just
                { stmts: resN.stmts <> bn.stmts <> resS.stmts
                , expr: PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_drop"
                    [ resS.expr, bn.ref ]
                , nextId: resS.nextId
                }
      "Data.String.CodeUnits", "uncons", [ sArg ]
        | ctx.moduleName /= "Data_String_CodeUnits" ->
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
              Just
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
      "Data.Lazy", "defer", [ arg ] ->
        case peelExpr arg of
          Abs params body
            | [ Tuple pId pLvl ] <- NEA.toArray params
            , totalUsagesOf (TcoLocal pId pLvl) (tcoAnalysisOf body) == 0 ->
                if isCheapLazyVal body then
                  let
                    resVal = translateValue translate ctx nextId body
                  in
                    Just
                      { stmts: resVal.stmts
                      , expr: PhpNamedCall "\\Data\\Lazy\\Phpurs_Lazy::of" [ resVal.expr ]
                      , nextId: resVal.nextId
                      }
                else
                  let
                    bodyCtx = (valueContext ctx)
                      { loops = [], isTail = false, inEffectBlock = false }
                    resBody = translate bodyCtx nextId body
                    useVars = Array.nub (closureCaptures ctx body)
                  in
                    Just
                      { stmts: []
                      , expr: PhpNew "\\Data\\Lazy\\Phpurs_Lazy"
                          [ PhpFunction useVars [] "" (resBody.stmts <> [ PhpReturn resBody.expr ])
                          ]
                      , nextId: resBody.nextId
                      }
          _ ->
            let
              resArg = translateValue translate ctx nextId arg
            in
              Just
                { stmts: resArg.stmts
                , expr: PhpNew "\\Data\\Lazy\\Phpurs_Lazy" [ resArg.expr ]
                , nextId: resArg.nextId
                }
      "Data.Lazy", "force", argsArr | Just { head: arg, tail: extra } <- Array.uncons argsArr ->
        let
          resArg = translateValue translate ctx nextId arg
          lzVar = "__lz_" <> show resArg.nextId
          forced = PhpTernary
            (PhpPropertyAccess (PhpVar lzVar) "done")
            (PhpPropertyAccess (PhpVar lzVar) "v")
            (PhpRaw ("($" <> lzVar <> ")->force()"))
        in
          if Array.null extra then
            Just
              { stmts: resArg.stmts <> [ PhpAssign lzVar resArg.expr ]
              , expr: forced
              , nextId: resArg.nextId + 1
              }
          else
            let
              resExtra = translateValues translate ctx (resArg.nextId + 1) extra
            in
              Just
                { stmts: resArg.stmts <> [ PhpAssign lzVar resArg.expr ] <> resExtra.stmts
                , expr: PhpCall forced resExtra.exprs
                , nextId: resExtra.nextId
                }
      "Record.Unsafe", "unsafeGet", [ keyArg, recArg ] ->
        let
          resK = translateValue translate ctx nextId keyArg
          resR = translateValue translate ctx resK.nextId recArg
          bk = bindSimple resR.nextId "__rug_k_" resK.expr
          br = bindSimple bk.nextId "__rug_r_" resR.expr
        in
          case bk.ref, br.ref of
            PhpString ks, _ ->
              Just
                { stmts: resK.stmts <> resR.stmts <> bk.stmts <> br.stmts
                , expr: PhpTernary
                    (PhpNamedCall "\\is_object" [ br.ref ])
                    (PhpBinOp "??" (PhpPropertyAccess br.ref ks) PhpNull)
                    (PhpBinOp "??" (PhpArrayIndex br.ref (PhpString ks)) PhpNull)
                , nextId: br.nextId
                }
            PhpVar kv, PhpVar rv ->
              Just
                { stmts: resK.stmts <> resR.stmts <> bk.stmts <> br.stmts
                , expr: PhpRaw
                    ( "(\\is_object($" <> rv <> ") ? ($" <> rv <> "->{$" <> kv <> "} ?? null) : ($"
                        <> rv
                        <> "[$"
                        <> kv
                        <> "] ?? null))"
                    )
                , nextId: br.nextId
                }
            _, _ -> Nothing
      "Record.Builder", "copyRecord", [ recArg ] ->
        let
          resR = translateValue translate ctx nextId recArg
          br = bindSimple resR.nextId "__rb_c_" resR.expr
        in
          Just
            { stmts: resR.stmts <> br.stmts
            , expr: PhpTernary (PhpNamedCall "\\is_object" [ br.ref ]) (PhpClone br.ref) br.ref
            , nextId: br.nextId
            }
      "Record.Builder", "unsafeInsert", [ keyArg, valArg, recArg ] ->
        let
          resK = translateValue translate ctx nextId keyArg
          resV = translateValue translate ctx resK.nextId valArg
          resR = translateValue translate ctx resV.nextId recArg
          bk = bindSimple resR.nextId "__rb_k_" resK.expr
          br = bindSimple bk.nextId "__rb_r_" resR.expr
        in
          case bk.ref, br.ref of
            PhpString ks, PhpVar rv | isSimpleFieldName ks ->
              Just
                { stmts: resK.stmts <> resV.stmts <> resR.stmts <> bk.stmts <> br.stmts
                    <>
                      [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                          [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString ks)) resV.expr ]
                          [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) ks) resV.expr ]
                      ]
                , expr: PhpVar rv
                , nextId: br.nextId
                }
            _, _ -> Nothing
      "Record.Builder", "unsafeDelete", [ keyArg, recArg ] ->
        let
          resK = translateValue translate ctx nextId keyArg
          resR = translateValue translate ctx resK.nextId recArg
          bk = bindSimple resR.nextId "__rb_k_" resK.expr
          br = bindSimple bk.nextId "__rb_r_" resR.expr
        in
          case bk.ref, br.ref of
            PhpString ks, PhpVar rv | isSimpleFieldName ks ->
              Just
                { stmts: resK.stmts <> resR.stmts <> bk.stmts <> br.stmts
                    <>
                      [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                          [ PhpRaw ("unset($" <> rv <> "[\"" <> ks <> "\"])") ]
                          [ PhpRaw ("unset($" <> rv <> "->{'" <> ks <> "'})") ]
                      ]
                , expr: PhpVar rv
                , nextId: br.nextId
                }
            _, _ -> Nothing
      "Record.Builder", "unsafeRename", [ k1Arg, k2Arg, recArg ] ->
        let
          resK1 = translateValue translate ctx nextId k1Arg
          resK2 = translateValue translate ctx resK1.nextId k2Arg
          resR = translateValue translate ctx resK2.nextId recArg
          br = bindSimple resR.nextId "__rb_r_" resR.expr
        in
          case resK1.expr, resK2.expr, br.ref of
            PhpString k1, PhpString k2, PhpVar rv | isSimpleFieldName k1 && isSimpleFieldName k2 ->
              Just
                { stmts: resK1.stmts <> resK2.stmts <> resR.stmts <> br.stmts
                    <>
                      [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                          [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString k2))
                              (PhpArrayIndex (PhpVar rv) (PhpString k1))
                          , PhpRaw ("unset($" <> rv <> "[\"" <> k1 <> "\"])")
                          ]
                          [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) k2)
                              (PhpPropertyAccess (PhpVar rv) k1)
                          , PhpRaw ("unset($" <> rv <> "->{'" <> k1 <> "'})")
                          ]
                      ]
                , expr: PhpVar rv
                , nextId: br.nextId
                }
            _, _, _ -> Nothing
      "Record.Builder", "unsafeModify", [ keyArg, fnArg, recArg ] ->
        case peelExpr fnArg of
          Abs params fnBody | [ Tuple pId pLvl ] <- NEA.toArray params ->
            let
              resK = translateValue translate ctx nextId keyArg
              resR = translateValue translate ctx resK.nextId recArg
              br = bindSimple resR.nextId "__rb_r_" resR.expr
            in
              case resK.expr, br.ref of
                PhpString ks, PhpVar rv | isSimpleFieldName ks ->
                  let
                    oldP = localId pId pLvl
                    curVar = "__rb_v_" <> show br.nextId
                    bodyCtx = (valueContext ctx)
                      { boundVars = Map.insert oldP curVar ctx.boundVars
                      , scalarRecordVars = Map.delete oldP ctx.scalarRecordVars
                      }
                    resBody = translateValue translate bodyCtx (br.nextId + 1) fnBody
                  in
                    Just
                      { stmts: resK.stmts <> resR.stmts <> br.stmts
                          <>
                            [ PhpAssign curVar
                                ( PhpTernary (PhpNamedCall "\\is_array" [ PhpVar rv ])
                                    (PhpArrayIndex (PhpVar rv) (PhpString ks))
                                    (PhpPropertyAccess (PhpVar rv) ks)
                                )
                            ]
                          <> resBody.stmts
                          <>
                            [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                                [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString ks))
                                    resBody.expr
                                ]
                                [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) ks) resBody.expr ]
                            ]
                      , expr: PhpVar rv
                      , nextId: resBody.nextId
                      }
                _, _ -> Nothing
          _ -> Nothing
      "Data.Number", name, [ arg ] | Just phpFn <- unaryNumberBuiltin name ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall phpFn [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.Number", name, [ a, b ] | Just phpFn <- binaryNumberBuiltin name ->
        let
          resA = translateValue translate ctx nextId a
          resB = translateValue translate ctx resA.nextId b
        in
          Just
            { stmts: resA.stmts <> resB.stmts
            , expr: PhpNamedCall phpFn [ resA.expr, resB.expr ]
            , nextId: resB.nextId
            }
      _, _, _ -> Nothing
  UncurriedApp innerFn [ lt, eq, gt ]
    | Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) <- peelExpr innerFn
    , isPrimOrdImpl name
    , [ x, y ] <- flatArgs ->
        translatePrimOrdImpl translate ctx nextId name lt eq gt x y
  _ -> Nothing
  where
  isSimpleFieldName s =
    s /= ""
      && not (String.contains (Pattern "'") s)
      && not (String.contains (Pattern "\"") s)
      && not (String.contains (Pattern "\\") s)
      && not (String.contains (Pattern "$") s)
      && not (String.contains (Pattern "\n") s)
      && not (String.contains (Pattern "\r") s)

  isCheapLazyVal e = case peelExpr e of
    Lit (LitInt _) -> true
    Lit (LitNumber _) -> true
    Lit (LitString _) -> true
    Lit (LitChar _) -> true
    Lit (LitBoolean _) -> true
    Local _ _ -> true
    Var _ -> true
    _ -> false

  peelExpr (TcoExpr _ s) = case s of
    Typed _ inner -> peelExpr inner
    TypeApp inner _ -> peelExpr inner
    other -> other

  isPrimOrdImpl name =
    name == "ordIntImpl"
      || name == "ordStringImpl"
      || name == "ordCharImpl"
      || name == "ordBooleanImpl"
      || name == "ordNumberImpl"

  translatePrimOrdImpl tr c nid name lt eq gt x y =
    let
      res = translateValues tr c nid [ lt, eq, gt, x, y ]
    in
      case res.exprs of
        [ ltE, eqE, gtE, xE, yE ] ->
          let
            bx = bindSimple res.nextId "__ox_" xE
            by = bindSimple bx.nextId "__oy_" yE
            lhs = if name == "ordNumberImpl" then PhpUnaryOp "(float) " bx.ref else bx.ref
            rhs = if name == "ordNumberImpl" then PhpUnaryOp "(float) " by.ref else by.ref
          in
            Just
              { stmts: res.stmts <> bx.stmts <> by.stmts
              , expr: PhpTernary (PhpBinOp "<" lhs rhs) ltE
                  (PhpTernary (PhpBinOp "===" lhs rhs) eqE gtE)
              , nextId: by.nextId
              }
        _ -> Nothing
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

  unaryNumberBuiltin = case _ of
    "abs" -> Just "\\abs"
    "acos" -> Just "\\acos"
    "asin" -> Just "\\asin"
    "atan" -> Just "\\atan"
    "ceil" -> Just "\\ceil"
    "cos" -> Just "\\cos"
    "exp" -> Just "\\exp"
    "floor" -> Just "\\floor"
    "isFinite" -> Just "\\is_finite"
    "isNaN" -> Just "\\is_nan"
    "log" -> Just "\\log"
    "round" -> Just "\\round"
    "sin" -> Just "\\sin"
    "sqrt" -> Just "\\sqrt"
    "tan" -> Just "\\tan"
    _ -> Nothing

  binaryNumberBuiltin = case _ of
    "atan2" -> Just "\\atan2"
    "pow" -> Just "\\pow"
    "remainder" -> Just "\\fmod"
    _ -> Nothing

translateUncurriedApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> Array TcoExpr
  -> TranslationResult
translateUncurriedApp translate ctx nextId tcoExpr fn args =
  case translateEffectLoopCall translate ctx nextId tcoExpr of
    Just lowered -> lowered
    Nothing -> case translatePureRecCall translate ctx nextId tcoExpr of
      Just lowered -> lowered
      Nothing -> case translateArrayLoopCall translate ctx nextId tcoExpr of
        Just lowered -> lowered
        Nothing -> case translateUncurriedIntrinsic translate ctx nextId fn args of
          Just intrinsic -> intrinsic
          Nothing ->
            let
              resFn = translateValue translate ctx nextId fn
              resArgs = translateValues translate ctx resFn.nextId args
              tailTarget = case resFn.expr of
                PhpGlobalVar mbMod name ->
                  let
                    fullName = fromMaybe "" (map (\m -> String.joinWith "_" m <> "_") mbMod) <> name
                  in
                    findTailTarget ctx fullName
                PhpVar name -> findTailTarget ctx name
                _ -> Nothing
            in
              case tailTarget of
                Just loop -> translateTailJump loop resArgs
                Nothing ->
                  { stmts: resFn.stmts <> resArgs.stmts
                  , expr: PhpCall resFn.expr resArgs.exprs
                  , nextId: resArgs.nextId
                  }

translateUncurriedEffectApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> TranslationResult
translateUncurriedEffectApp translate ctx nextId fn args =
  case translateUncurriedEffectIntrinsic translate ctx nextId fn args of
    Just lowered -> lowered
    Nothing ->
      let
        resFn = translateValue translate ctx nextId fn
        resArgs = translateValues translate ctx resFn.nextId args
      in
        { stmts: resFn.stmts <> resArgs.stmts
        , expr: PhpCall resFn.expr resArgs.exprs
        , nextId: resArgs.nextId
        }

translateUncurriedIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateUncurriedIntrinsic translate ctx nextId fn args = case peelFn fn, args of
  Var (Qualified (Just (ModuleName "Record.Unsafe.Union")) (Ident "unsafeUnionFn")), [ r1, r2 ] ->
    let
      res1 = translateValue translate ctx nextId r1
      res2 = translateValue translate ctx res1.nextId r2
    in
      Just
        { stmts: res1.stmts <> res2.stmts
        , expr: PhpUnaryOp "(object)"
            ( PhpBinOp "+"
                (PhpUnaryOp "(array)" res1.expr)
                (PhpUnaryOp "(array)" res2.expr)
            )
        , nextId: res2.nextId
        }
  Var (Qualified (Just (ModuleName "Data.Array")) (Ident "unsafeIndexImpl")), [ xs, i ] ->
    let
      resXs = translateValue translate ctx nextId xs
      resI = translateValue translate ctx resXs.nextId i
    in
      Just
        { stmts: resXs.stmts <> resI.stmts
        , expr: PhpArrayIndex resXs.expr resI.expr
        , nextId: resI.nextId
        }
  Var (Qualified (Just (ModuleName "Data.Array")) (Ident "indexImpl")), [ justE, nothingE, xs, i ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        let
          resXs = translateValue translate ctx nextId xs
          resI = translateValue translate ctx resXs.nextId i
          baseId = resI.nextId
          xsVar = "__ai_xs_" <> show baseId
          iVar = "__ai_i_" <> show baseId
          inBounds = PhpBinOp "&&"
            (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
            (PhpBinOp "<" (PhpVar iVar) (PhpNamedCall "\\count" [ PhpVar xsVar ]))
        in
          Just
            { stmts: resXs.stmts <> resI.stmts
                <> [ PhpAssign xsVar resXs.expr, PhpAssign iVar resI.expr ]
            , expr: PhpTernary inBounds
                ( PhpNew "\\Data\\Maybe\\Data_Maybe_Just"
                    [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar) ]
                )
                (PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance")
            , nextId: baseId + 1
            }
  Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)), [ lt, eq, gt, x, y ]
    | name == "ordIntImpl" || name == "ordStringImpl" || name == "ordCharImpl"
        || name == "ordBooleanImpl"
        || name == "ordNumberImpl" ->
        let
          res = translateValues translate ctx nextId [ lt, eq, gt, x, y ]
        in
          case res.exprs of
            [ ltE, eqE, gtE, xE, yE ] ->
              let
                xVar = "__ox_" <> show res.nextId
                yVar = "__oy_" <> show (res.nextId + 1)
                lhs =
                  if name == "ordNumberImpl" then PhpUnaryOp "(float) " (PhpVar xVar)
                  else PhpVar xVar
                rhs =
                  if name == "ordNumberImpl" then PhpUnaryOp "(float) " (PhpVar yVar)
                  else PhpVar yVar
              in
                Just
                  { stmts: res.stmts <> [ PhpAssign xVar xE, PhpAssign yVar yE ]
                  , expr: PhpTernary (PhpBinOp "<" lhs rhs) ltE
                      (PhpTernary (PhpBinOp "===" lhs rhs) eqE gtE)
                  , nextId: res.nextId + 2
                  }
            _ -> Nothing
  App innerFn innerArgs, [ x, y ]
    | Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) <- peelFn innerFn
    , [ lt, eq, gt ] <- toArray innerArgs
    , name == "ordIntImpl" || name == "ordStringImpl" || name == "ordCharImpl"
        || name == "ordBooleanImpl"
        || name == "ordNumberImpl" ->
        let
          res = translateValues translate ctx nextId [ lt, eq, gt, x, y ]
        in
          case res.exprs of
            [ ltE, eqE, gtE, xE, yE ] ->
              let
                xVar = "__ox_" <> show res.nextId
                yVar = "__oy_" <> show (res.nextId + 1)
                lhs =
                  if name == "ordNumberImpl" then PhpUnaryOp "(float) " (PhpVar xVar)
                  else PhpVar xVar
                rhs =
                  if name == "ordNumberImpl" then PhpUnaryOp "(float) " (PhpVar yVar)
                  else PhpVar yVar
              in
                Just
                  { stmts: res.stmts <> [ PhpAssign xVar xE, PhpAssign yVar yE ]
                  , expr: PhpTernary (PhpBinOp "<" lhs rhs) ltE
                      (PhpTernary (PhpBinOp "===" lhs rhs) eqE gtE)
                  , nextId: res.nextId + 2
                  }
            _ -> Nothing
  _, _ -> Nothing
  where
  peelFn (TcoExpr _ s) = case s of
    Typed _ inner -> peelFn inner
    TypeApp inner _ -> peelFn inner
    other -> other
  isMaybeJust e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) -> true
    _ -> false
  isMaybeNothing e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
    CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
    _ -> false

translateUncurriedEffectIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateUncurriedEffectIntrinsic translate ctx nextId fn args = case peelFn fn, args of
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "peekImpl")), [ justE, nothingE, i, xs ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        let
          resI = translateValue translate ctx nextId i
          resXs = translateValue translate ctx resI.nextId xs
          baseId = resXs.nextId
          iVar = "__st_i_" <> show baseId
          xsVar = "__st_a_" <> show baseId
          arrExpr = PhpPropertyAccess (PhpVar xsVar) "value"
          inBounds = PhpBinOp "&&"
            (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
            (PhpBinOp "<" (PhpVar iVar) (PhpNamedCall "\\count" [ arrExpr ]))
        in
          Just
            { stmts: resI.stmts <> resXs.stmts
                <> [ PhpAssign iVar resI.expr, PhpAssign xsVar resXs.expr ]
            , expr: PhpTernary inBounds
                (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpArrayIndex arrExpr (PhpVar iVar) ])
                (PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance")
            , nextId: baseId + 1
            }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pokeImpl")), [ i, val, xs ] ->
    let
      resI = translateValue translate ctx nextId i
      resV = translateValue translate ctx resI.nextId val
      resXs = translateValue translate ctx resV.nextId xs
      baseId = resXs.nextId
      iVar = "__st_i_" <> show baseId
      xsVar = "__st_a_" <> show baseId
      okVar = "__st_ok_" <> show baseId
      arrExpr = PhpPropertyAccess (PhpVar xsVar) "value"
      inBounds = PhpBinOp "&&"
        (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
        (PhpBinOp "<" (PhpVar iVar) (PhpNamedCall "\\count" [ arrExpr ]))
    in
      Just
        { stmts: resI.stmts <> resV.stmts <> resXs.stmts <>
            [ PhpAssign iVar resI.expr
            , PhpAssign xsVar resXs.expr
            , PhpAssign okVar (PhpBoolean false)
            , PhpIf inBounds
                [ PhpAssignExpr (PhpRaw ("($" <> xsVar <> ")->{'value'}[$" <> iVar <> "]"))
                    resV.expr
                , PhpAssign okVar (PhpBoolean true)
                ]
                []
            ]
        , expr: PhpVar okVar
        , nextId: baseId + 1
        }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pushImpl")), [ val, xs ] ->
    let
      resV = translateValue translate ctx nextId val
      resXs = translateValue translate ctx resV.nextId xs
      baseId = resXs.nextId
      xsVar = "__st_a_" <> show baseId
    in
      Just
        { stmts: resV.stmts <> resXs.stmts <>
            [ PhpAssign xsVar resXs.expr
            , PhpAssignExpr (PhpRaw ("($" <> xsVar <> ")->{'value'}[]")) resV.expr
            ]
        , expr: PhpNamedCall "\\count" [ PhpPropertyAccess (PhpVar xsVar) "value" ]
        , nextId: baseId + 1
        }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "lengthImpl")), [ xs ] ->
    let
      resXs = translateValue translate ctx nextId xs
    in
      Just
        { stmts: resXs.stmts
        , expr: PhpNamedCall "\\count" [ PhpPropertyAccess resXs.expr "value" ]
        , nextId: resXs.nextId
        }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "unsafeFreezeImpl")), [ xs ] ->
    let
      resXs = translateValue translate ctx nextId xs
    in
      Just
        { stmts: resXs.stmts
        , expr: PhpPropertyAccess resXs.expr "value"
        , nextId: resXs.nextId
        }
  _, _ -> Nothing
  where
  peelFn (TcoExpr _ s) = case s of
    Typed _ inner -> peelFn inner
    TypeApp inner _ -> peelFn inner
    other -> other
  isMaybeJust e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) -> true
    _ -> false
  isMaybeNothing e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
    CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
    _ -> false

translateAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> NEA.NonEmptyArray (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateAbs translate ctx nextId tcoExpr args body =
  let
    flattened = flattenNestedAbs (map (\(Tuple mbI lvl) -> localId mbI lvl) (toArray args)) body
    argsArray = flattened.args
    innerBody = flattened.body
    useVars = closureCaptures ctx tcoExpr
    bodyBound = foldl (flip Map.delete) ctx.boundVars argsArray
    bodyScalars = foldl (flip Map.delete) ctx.scalarRecordVars argsArray

    resBody = translate
      ((valueContext ctx) { boundVars = bodyBound, scalarRecordVars = bodyScalars, isTail = true })
      nextId
      innerBody
    types = extractFuncType tcoExpr
    argsWithTypes = zipArgsWithTypes argsArray types
    retType = getRetType (Array.length argsArray) types
  in
    { stmts: []
    , expr: PhpFunction useVars argsWithTypes retType
        (resBody.stmts <> [ PhpReturn resBody.expr ])
    , nextId: resBody.nextId
    }
  where
  flattenNestedAbs acc expr@(TcoExpr _ syntax) = case syntax of
    Abs more inner ->
      flattenNestedAbs (acc <> map (\(Tuple mbI lvl) -> localId mbI lvl) (toArray more)) inner
    Typed _ inner ->
      let
        nested = flattenNestedAbs acc inner
      in
        if Array.length nested.args > Array.length acc then nested
        else { args: acc, body: expr }
    _ -> { args: acc, body: expr }

translateUncurriedAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateUncurriedAbs translate ctx nextId tcoExpr args body =
  let
    argsArray = map (\(Tuple mbI lvl) -> localId mbI lvl) args
    useVars = closureCaptures ctx tcoExpr
    bodyBound = foldl (flip Map.delete) ctx.boundVars argsArray
    bodyScalars = foldl (flip Map.delete) ctx.scalarRecordVars argsArray

    resBody = translate
      ((valueContext ctx) { boundVars = bodyBound, scalarRecordVars = bodyScalars, isTail = true })
      nextId
      body
    types = extractFuncType tcoExpr
    argsWithTypes = zipArgsWithTypes argsArray types
    retType = getRetType (Array.length argsArray) types
  in
    { stmts: []
    , expr: PhpFunction useVars argsWithTypes retType
        (resBody.stmts <> [ PhpReturn resBody.expr ])
    , nextId: resBody.nextId
    }

translateUncurriedEffectAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateUncurriedEffectAbs translate ctx nextId tcoExpr args body =
  let
    argsArray = map (\(Tuple mbI lvl) -> localId mbI lvl) args
    useVars = closureCaptures ctx tcoExpr
    bodyBound = foldl (flip Map.delete) ctx.boundVars argsArray
    bodyScalars = foldl (flip Map.delete) ctx.scalarRecordVars argsArray
    resBody = translate
      ( (valueContext ctx)
          { boundVars = bodyBound, scalarRecordVars = bodyScalars, inEffectBlock = true }
      )
      nextId
      body
    types = extractFuncType tcoExpr
    argsWithTypes = zipArgsWithTypes argsArray types
    retType = getRetType (Array.length argsArray) types
    -- Saturating an EffectFn executes its body once. Explicit effect nodes
    -- have already been lowered to statements and a result; that result may
    -- itself be an action or canceler and must not be executed here.
    bodyExpr = executeIfOpaque body resBody.expr
  in
    { stmts: []
    , expr: PhpFunction useVars argsWithTypes retType (resBody.stmts <> [ PhpReturn bodyExpr ])
    , nextId: resBody.nextId
    }

translateAccessor
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> BackendAccessor
  -> TranslationResult
translateAccessor translate ctx nextId e acc =
  case acc, peelAcc e of
    GetProp prop, Accessor inner (GetCtorField _ _ _ _ "value0" 0)
      | Just localName <- peelLocalName inner
      , Just fields <- Map.lookup (localName <> ".value0") ctx.scalarRecordVars
      , Just scalarVar <- Map.lookup prop fields ->
          { stmts: [], expr: PhpVar scalarVar, nextId }
    _, _ -> case scalarFieldName acc, peelLocalName e of
      Just prop, Just localName
        | Just fields <- Map.lookup localName ctx.scalarRecordVars
        , Just scalarVar <- Map.lookup prop fields ->
            { stmts: [], expr: PhpVar scalarVar, nextId }
      _, _ ->
        let
          res = translateValue translate ctx nextId e
        in
          case acc of
            GetProp prop ->
              { stmts: res.stmts, expr: PhpRecordAccess res.expr prop, nextId: res.nextId }
            GetIndex idx ->
              { stmts: res.stmts, expr: PhpArrayIndex res.expr (PhpInt idx), nextId: res.nextId }
            GetCtorField _ _ _ _ prop _ ->
              { stmts: res.stmts, expr: PhpPropertyAccess res.expr prop, nextId: res.nextId }
  where
  peelAcc (TcoExpr _ syntax) = case syntax of
    Typed _ inner -> peelAcc inner
    TypeApp inner _ -> peelAcc inner
    other -> other
  scalarFieldName = case _ of
    GetProp prop -> Just prop
    GetCtorField _ _ _ _ prop _ -> Just prop
    _ -> Nothing
  peelLocalName (TcoExpr _ syntax) = case syntax of
    Typed _ inner -> peelLocalName inner
    TypeApp inner _ -> peelLocalName inner
    Local ident level -> Just (localId ident level)
    _ -> Nothing

