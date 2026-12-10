-- | Direct lowering for uncurried primitive intrinsics (`Record.Unsafe.Union`,
-- | `Data.Array.{unsafeIndexImpl, indexImpl}`, and uncurried `Data.Ord` impls).
module Phpurs.CodeGen.Intrinsics.Uncurried
  ( translateUncurriedIntrinsic
  ) where

import Prelude

import Data.Array.NonEmpty (toArray)
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Intrinsics.Common (isPrimOrdImpl, translatePrimOrdImpl)
import Phpurs.CodeGen.TcoHelpers
  ( inBoundsCheck
  , isMaybeJust
  , isMaybeNothing
  , justClass
  , nothingInstance
  , peelType
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translateUncurriedIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateUncurriedIntrinsic translate ctx nextId fn args = case peelType fn, args of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Record.Unsafe.Union")) (Ident "unsafeUnionFn"))),
  [ r1, r2 ] ->
    Just (lowerUnsafeUnion translate ctx nextId r1 r2)
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array")) (Ident "unsafeIndexImpl"))),
  [ xs, i ] ->
    Just (lowerUnsafeIndex translate ctx nextId xs i)
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array")) (Ident "indexImpl"))),
  [ justE, nothingE, xs, i ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        Just (lowerArrayIndexImpl translate ctx nextId xs i)
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name))), [ lt, eq, gt, x, y ]
    | isPrimOrdImpl name ->
        translatePrimOrdImpl translate ctx nextId name lt eq gt x y
  TcoExpr _ (App innerFn innerArgs), [ x, y ]
    | TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name))) <- peelType innerFn
    , [ lt, eq, gt ] <- toArray innerArgs
    , isPrimOrdImpl name ->
        translatePrimOrdImpl translate ctx nextId name lt eq gt x y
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
    inBounds = inBoundsCheck (PhpVar iVar) (PhpVar xsVar)
  in
    { stmts: resXs.stmts <> resI.stmts
        <> [ PhpAssign xsVar resXs.expr, PhpAssign iVar resI.expr ]
    , expr: PhpTernary inBounds
        (PhpNew justClass [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar) ])
        nothingInstance
    , nextId: baseId + 1
    }
