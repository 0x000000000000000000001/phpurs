-- | Shared helpers for direct intrinsic lowering: simple operand binding,
-- | primitive `Data.Ord` comparison lowering and `Data.Semiring` `Int` ops.
module Phpurs.CodeGen.Intrinsics.Common
  ( bindSimple
  , isPrimOrdImpl
  , translatePrimOrdImpl
  , translateSemiringIntrinsic
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValues)
import Phpurs.CodeGen.Operators (translateOperator2)
import Phpurs.CodeGen.TcoHelpers (exactGlobalFn)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.Syntax (BackendOperator2(..), BackendOperatorNum(..))

type BoundExpr = { stmts :: Array PhpExpr, ref :: PhpExpr, nextId :: Int }

bindSimple :: Int -> String -> PhpExpr -> BoundExpr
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

isPrimOrdImpl :: String -> Boolean
isPrimOrdImpl name =
  name == "ordIntImpl"
    || name == "ordStringImpl"
    || name == "ordCharImpl"
    || name == "ordBooleanImpl"
    || name == "ordNumberImpl"

translatePrimOrdImpl
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
translatePrimOrdImpl translate ctx nextId name lt eq gt x y =
  let
    res = translateValues translate ctx nextId [ lt, eq, gt, x, y ]
  in
    case res.exprs of
      [ ltE, eqE, gtE, xE, yE ] ->
        let
          bx = bindSimple res.nextId "__ox_" xE
          by = bindSimple bx.nextId "__oy_" yE
        in
          if name == "ordStringImpl" then
            let
              cmpVar = "__oc_" <> show by.nextId
            in
              Just
                { stmts: res.stmts <> bx.stmts <> by.stmts
                    <> [ PhpAssign cmpVar (PhpNamedCall "\\strcmp" [ bx.ref, by.ref ]) ]
                , expr: PhpTernary (PhpBinOp "<" (PhpVar cmpVar) (PhpInt 0)) ltE
                    (PhpTernary (PhpBinOp "===" (PhpVar cmpVar) (PhpInt 0)) eqE gtE)
                , nextId: by.nextId + 1
                }
          else
            let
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

translateSemiringIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateSemiringIntrinsic translate ctx nextId fnName args
  | ctx.moduleName == "Data_Semiring" = Nothing
  | otherwise = case fnName, args of
      "intAdd", [ aArg, bArg ] -> lowerIntAdd translate ctx nextId aArg bArg
      "intMul", [ aArg, bArg ] -> lowerIntMul translate ctx nextId aArg bArg
      _, _ -> Nothing

lowerIntAdd
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> Maybe TranslationResult
lowerIntAdd translate ctx nextId aArg bArg =
  let
    res = translateValues translate ctx nextId [ aArg, bArg ]
  in
    case res.exprs of
      [ aExpr, bExpr ] ->
        let
          ra = bindSimple res.nextId "__ia_l_" aExpr
          rb = bindSimple ra.nextId "__ia_r_" bExpr
          resVar = "__ia_v_" <> show rb.nextId
          bothInt = PhpBinOp "&&"
            (PhpNamedCall "\\is_int" [ ra.ref ])
            (PhpNamedCall "\\is_int" [ rb.ref ])
          inInt32 = PhpBinOp "&&"
            (PhpNamedCall "\\is_int" [ PhpVar resVar ])
            ( PhpBinOp "&&"
                (PhpBinOp ">=" (PhpVar resVar) (PhpInt bottom))
                (PhpBinOp "<=" (PhpVar resVar) (PhpInt top))
            )
          fallback = PhpNamedCall (exactGlobalFn "Data.Semiring" "intAdd") [ ra.ref, rb.ref ]
        in
          Just
            { stmts: res.stmts <> ra.stmts <> rb.stmts
                <>
                  [ PhpIf bothInt [ PhpAssign resVar (PhpBinOp "+" ra.ref rb.ref) ]
                      [ PhpAssign resVar PhpNull ]
                  , PhpIf (PhpUnaryOp "!" inInt32) [ PhpAssign resVar fallback ] []
                  ]
            , expr: PhpVar resVar
            , nextId: rb.nextId + 1
            }
      _ -> Nothing

lowerIntMul
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> Maybe TranslationResult
lowerIntMul translate ctx nextId aArg bArg =
  let
    res = translateValues translate ctx nextId [ aArg, bArg ]
  in
    case res.exprs of
      [ aExpr, bExpr ] ->
        let
          ra = bindSimple res.nextId "__im_l_" aExpr
          rb = bindSimple ra.nextId "__im_r_" bExpr
          bothInt = PhpBinOp "&&"
            (PhpNamedCall "\\is_int" [ ra.ref ])
            (PhpNamedCall "\\is_int" [ rb.ref ])
          fallback = PhpNamedCall (exactGlobalFn "Data.Semiring" "intMul") [ ra.ref, rb.ref ]
        in
          Just
            { stmts: res.stmts <> ra.stmts <> rb.stmts
            , expr: PhpTernary bothInt
                (translateOperator2 (OpIntNum OpMultiply) ra.ref rb.ref)
                fallback
            , nextId: rb.nextId
            }
      _ -> Nothing
