-- | Shared helpers for direct intrinsic lowering: expression peeling, simple
-- | operand binding and primitive `Data.Ord` comparison lowering.
module Phpurs.CodeGen.Intrinsics.Common
  ( BoundExpr
  , bindSimple
  , isPrimOrdImpl
  , peelExpr
  , translatePrimOrdImpl
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValues)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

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
