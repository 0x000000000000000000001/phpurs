-- | Direct lowering for uncurried primitive intrinsics (`Record.Unsafe.Union`,
-- | `Data.Array.{unsafeIndexImpl, indexImpl}`, and uncurried `Data.Ord` impls).
module Phpurs.CodeGen.Intrinsics.Uncurried
  ( translateUncurriedIntrinsic
  ) where

import Prelude

import Data.Array.NonEmpty (toArray)
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue, translateValues)
import Phpurs.CodeGen.Intrinsics.Common (isPrimOrdImpl, peelExpr)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translateUncurriedIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateUncurriedIntrinsic translate ctx nextId fn args = case peelExpr fn, args of
  Var (Qualified (Just (ModuleName "Record.Unsafe.Union")) (Ident "unsafeUnionFn")), [ r1, r2 ] ->
    Just (lowerUnsafeUnion translate ctx nextId r1 r2)
  Var (Qualified (Just (ModuleName "Data.Array")) (Ident "unsafeIndexImpl")), [ xs, i ] ->
    Just (lowerUnsafeIndex translate ctx nextId xs i)
  Var (Qualified (Just (ModuleName "Data.Array")) (Ident "indexImpl")), [ justE, nothingE, xs, i ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        Just (lowerArrayIndexImpl translate ctx nextId xs i)
  Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)), [ lt, eq, gt, x, y ]
    | isPrimOrdImpl name ->
        lowerUncurriedOrd translate ctx nextId name lt eq gt x y
  App innerFn innerArgs, [ x, y ]
    | Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) <- peelExpr innerFn
    , [ lt, eq, gt ] <- toArray innerArgs
    , isPrimOrdImpl name ->
        lowerUncurriedOrd translate ctx nextId name lt eq gt x y
  _, _ -> Nothing

lowerUnsafeUnion
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerUnsafeUnion translate ctx nextId r1 r2 =
  let
    res1 = translateValue translate ctx nextId r1
    res2 = translateValue translate ctx res1.nextId r2
  in
    { stmts: res1.stmts <> res2.stmts
    , expr: PhpUnaryOp "(object)"
        (PhpBinOp "+" (PhpUnaryOp "(array)" res1.expr) (PhpUnaryOp "(array)" res2.expr))
    , nextId: res2.nextId
    }

lowerUnsafeIndex
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerUnsafeIndex translate ctx nextId xs i =
  let
    resXs = translateValue translate ctx nextId xs
    resI = translateValue translate ctx resXs.nextId i
  in
    { stmts: resXs.stmts <> resI.stmts
    , expr: PhpArrayIndex resXs.expr resI.expr
    , nextId: resI.nextId
    }

lowerArrayIndexImpl
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerArrayIndexImpl translate ctx nextId xs i =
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
    { stmts: resXs.stmts <> resI.stmts
        <> [ PhpAssign xsVar resXs.expr, PhpAssign iVar resI.expr ]
    , expr: PhpTernary inBounds
        (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar) ])
        (PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance")
    , nextId: baseId + 1
    }

lowerUncurriedOrd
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
lowerUncurriedOrd translate ctx nextId name lt eq gt x y =
  let
    res = translateValues translate ctx nextId [ lt, eq, gt, x, y ]
  in
    case res.exprs of
      [ ltE, eqE, gtE, xE, yE ] ->
        let
          xVar = "__ox_" <> show res.nextId
          yVar = "__oy_" <> show (res.nextId + 1)
          lhs = if name == "ordNumberImpl" then PhpUnaryOp "(float) " (PhpVar xVar) else PhpVar xVar
          rhs = if name == "ordNumberImpl" then PhpUnaryOp "(float) " (PhpVar yVar) else PhpVar yVar
        in
          Just
            { stmts: res.stmts <> [ PhpAssign xVar xE, PhpAssign yVar yE ]
            , expr: PhpTernary (PhpBinOp "<" lhs rhs) ltE
                (PhpTernary (PhpBinOp "===" lhs rhs) eqE gtE)
            , nextId: res.nextId + 2
            }
      _ -> Nothing

isMaybeJust :: TcoExpr -> Boolean
isMaybeJust e = case peelExpr e of
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) -> true
  _ -> false

isMaybeNothing :: TcoExpr -> Boolean
isMaybeNothing e = case peelExpr e of
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
  _ -> false
