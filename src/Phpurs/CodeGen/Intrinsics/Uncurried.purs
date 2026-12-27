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
import Phpurs.CodeGen.Intrinsics.Common (bindSimple, isPrimOrdImpl, translatePrimOrdImpl)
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
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array")) (Ident "replicateImpl"))),
  [ nArg, vArg ]
    | ctx.moduleName /= "Data_Array" ->
        Just (lowerReplicateImpl translate ctx nextId nArg vArg)
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array")) (Ident "sliceImpl"))),
  [ sArg, eArg, lArg ] ->
    Just (lowerSliceImpl translate ctx nextId sArg eArg lArg)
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

lowerReplicateImpl
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerReplicateImpl translate ctx nextId nArg vArg =
  let
    resN = translateValue translate ctx nextId nArg
    resV = translateValue translate ctx resN.nextId vArg
  in
    case resN.expr of
      PhpInt k | k < 1 ->
        { stmts: resN.stmts <> resV.stmts, expr: PhpArray [], nextId: resV.nextId }
      PhpInt k ->
        { stmts: resN.stmts <> resV.stmts
        , expr: PhpNamedCall "\\array_fill" [ PhpInt 0, PhpInt k, resV.expr ]
        , nextId: resV.nextId
        }
      _ ->
        let
          bn = bindSimple resV.nextId "__ar_n_" resN.expr
        in
          { stmts: resN.stmts <> resV.stmts <> bn.stmts
          , expr: PhpTernary (PhpBinOp "<" bn.ref (PhpInt 1)) (PhpArray [])
              (PhpNamedCall "\\array_fill" [ PhpInt 0, bn.ref, resV.expr ])
          , nextId: bn.nextId
          }

lowerSliceImpl
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerSliceImpl translate ctx nextId sArg eArg lArg =
  let
    resS = translateValue translate ctx nextId sArg
    resE = translateValue translate ctx resS.nextId eArg
    resL = translateValue translate ctx resE.nextId lArg
    bs = bindSimple resL.nextId "__as_s_" resS.expr
    be = bindSimple bs.nextId "__as_e_" resE.expr
    bl = bindSimple be.nextId "__as_l_" resL.expr
    uid = bl.nextId
    lenVar = "__as_len_" <> show uid
    startVar = "__as_st_" <> show uid
    endVar = "__as_en_" <> show uid
    lenRef = PhpVar lenVar
    startExpr = clampSliceBound bs.ref lenRef
    endExpr = clampSliceBound be.ref lenRef
    useConstStart = bs.ref == PhpInt 0
    startRef = if useConstStart then PhpInt 0 else PhpVar startVar
    startStmt = if useConstStart then [] else [ PhpAssign startVar startExpr ]
    endRef = PhpVar endVar
  in
    { stmts: resS.stmts <> resE.stmts <> resL.stmts <> bs.stmts <> be.stmts <> bl.stmts
        <> [ PhpAssign lenVar (PhpNamedCall "\\count" [ bl.ref ]) ]
        <> startStmt
        <> [ PhpAssign endVar endExpr ]
    , expr: PhpTernary (PhpBinOp "<=" endRef startRef) (PhpArray [])
        ( PhpNamedCall "\\array_slice"
            [ bl.ref
            , startRef
            , if useConstStart then endRef else PhpBinOp "-" endRef startRef
            ]
        )
    , nextId: uid + 1
    }

clampSliceBound :: PhpExpr -> PhpExpr -> PhpExpr
clampSliceBound idx lenRef = case idx of
  PhpInt 0 -> PhpInt 0
  PhpInt k | k > 0 -> PhpNamedCall "\\min" [ PhpInt k, lenRef ]
  PhpInt k -> PhpNamedCall "\\max" [ PhpBinOp "+" lenRef (PhpInt k), PhpInt 0 ]
  _ ->
    PhpTernary (PhpBinOp "<" idx (PhpInt 0))
      (PhpNamedCall "\\max" [ PhpBinOp "+" lenRef idx, PhpInt 0 ])
      (PhpNamedCall "\\min" [ idx, lenRef ])
