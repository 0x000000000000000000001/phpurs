-- | Shared helpers for direct intrinsic lowering: expression peeling, simple
-- | operand binding and primitive `Data.Ord` comparison lowering.
module Phpurs.CodeGen.Intrinsics.Common
  ( BoundExpr
  , bindSimple
  , isPrimOrdImpl
  , peelExpr
  , translatePrimOrdImpl
  , translateSemiringIntrinsic
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValues)
import Phpurs.CodeGen.Operators (translateOperator2)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendSyntax(..)
  )

type BoundExpr = { stmts :: Array PhpExpr, ref :: PhpExpr, nextId :: Int }

peelExpr :: TcoExpr -> BackendSyntax TcoExpr
peelExpr (TcoExpr _ s) = case s of
  Typed _ inner -> peelExpr inner
  TypeApp inner _ -> peelExpr inner
  other -> other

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
      "intAdd", [ aArg, bArg ] ->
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
                fallback = PhpNamedCall
                  "\\Data\\Semiring\\majData_majSemiring_intmajAdd__phpurs_exact"
                  [ ra.ref, rb.ref ]
              in
                Just
                  { stmts: res.stmts <> ra.stmts <> rb.stmts
                      <>
                        [ PhpIf bothInt [ PhpAssign resVar (PhpBinOp "+" ra.ref rb.ref) ]
                            [ PhpAssign resVar PhpNull ]
                        , PhpIf (PhpUnaryOp "!" (PhpNamedCall "\\is_int" [ PhpVar resVar ]))
                            [ PhpAssign resVar fallback ]
                            []
                        ]
                  , expr: PhpVar resVar
                  , nextId: rb.nextId + 1
                  }
            _ -> Nothing
      "intMul", [ aArg, bArg ] ->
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
                fallback = PhpNamedCall
                  "\\Data\\Semiring\\majData_majSemiring_intmajMul__phpurs_exact"
                  [ ra.ref, rb.ref ]
              in
                Just
                  { stmts: res.stmts <> ra.stmts <> rb.stmts
                  , expr: PhpTernary bothInt
                      (translateOperator2 (OpIntNum OpMultiply) ra.ref rb.ref)
                      fallback
                  , nextId: rb.nextId
                  }
            _ -> Nothing
      _, _ -> Nothing
