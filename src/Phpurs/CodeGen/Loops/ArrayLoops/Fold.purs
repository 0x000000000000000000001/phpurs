-- | Direct PHP `while` loop lowering for `foldlArray` (with producer fusion)
-- | and `foldrArray`, for both inline lambdas and top-level function references.
module Phpurs.CodeGen.Loops.ArrayLoops.Fold
  ( lowerFoldlArray
  , lowerFoldlArrayVar
  , lowerFoldrArray
  , lowerFoldrArrayVar
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.FoldFuse
  ( FoldLoopResult
  , emitFoldlArrayMap
  , emitFoldlFilter
  , emitFoldlMapWithIndex
  , emitFoldlMapWithIndexTuple
  )
import Phpurs.CodeGen.Loops.ArrayLoops.FoldScalar (tryLowerOptimizedFoldl)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( decStmt
  , incStmt
  , isTupleCtor
  , matchCall2
  )
import Phpurs.CodeGen.Loops.Common (TwoArgAbs, matchOneArgAbs, matchTwoArgAbs)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendSyntax(..)
  , Level
  )

lowerFoldlArray
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldlArray translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
  in
    case matchCall2 "Data.FunctorWithIndex" "mapWithIndexArray" xs of
      Just { a: mapFn, b: innerXs } | isTupleCtor mapFn ->
        let
          resXs = translateValue translate ctx resInit.nextId innerXs
          loopRes = emitFoldlMapWithIndexTuple translate ctx resXs.nextId foldAbs resInit.expr
            resXs.expr
        in
          finishFusedFold resInit resXs loopRes
      Just { a: mapFn, b: innerXs } | Just mapAbs <- matchTwoArgAbs mapFn ->
        let
          resXs = translateValue translate ctx resInit.nextId innerXs
          loopRes = emitFoldlMapWithIndex translate ctx resXs.nextId foldAbs mapAbs resInit.expr
            resXs.expr
        in
          finishFusedFold resInit resXs loopRes
      _ -> case matchCall2 "Data.Functor" "arrayMap" xs of
        Just { a: mapFn, b: innerXs } | Just mapAbs <- matchOneArgAbs mapFn ->
          let
            resXs = translateValue translate ctx resInit.nextId innerXs
            loopRes = emitFoldlArrayMap translate ctx resXs.nextId foldAbs mapAbs resInit.expr
              resXs.expr
          in
            finishFusedFold resInit resXs loopRes
        _ -> case matchCall2 "Data.Array" "filterImpl" xs of
          Just { a: predFn, b: innerXs } | Just predAbs <- matchOneArgAbs predFn ->
            let
              resXs = translateValue translate ctx resInit.nextId innerXs
              loopRes = emitFoldlFilter translate ctx resXs.nextId foldAbs predAbs resInit.expr
                resXs.expr
            in
              finishFusedFold resInit resXs loopRes
          _ -> lowerFoldlArrayPlain translate ctx nextId resInit foldAbs initArg xs

finishFusedFold :: TranslationResult -> TranslationResult -> FoldLoopResult -> TranslationResult
finishFusedFold resInit resXs loopRes =
  { stmts: resInit.stmts <> resXs.stmts <> loopRes.stmts
  , expr: PhpVar loopRes.accVar
  , nextId: loopRes.nextId
  }

lowerFoldlArrayPlain
  :: Translate
  -> TranslationContext
  -> Int
  -> TranslationResult
  -> TwoArgAbs
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerFoldlArrayPlain translate ctx origNextId resInit foldAbs initArg xs =
  case tryLowerArraySum translate ctx resInit foldAbs xs true of
    Just sumRes -> sumRes
    Nothing -> case tryLowerOptimizedFoldl translate ctx origNextId foldAbs initArg xs of
      Just optRes -> optRes
      Nothing ->
        let
          resXs = translateValue translate ctx resInit.nextId xs
          baseId = resXs.nextId
          accVar = "__al_acc_" <> show baseId
          srcVar = "__al_src_" <> show baseId
          lenVar = "__al_len_" <> show baseId
          iVar = "__al_i_" <> show baseId
          oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
          oldX = localId foldAbs.p2Id foldAbs.p2Lvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = (valueContext ctx)
            { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
            , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
            }
          resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                , PhpAssign iVar (PhpInt 0)
                , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                    ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                        <> resBody.stmts
                        <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
                    )
                ]
          , expr: PhpVar accVar
          , nextId: resBody.nextId
          }

tryLowerArraySum
  :: Translate
  -> TranslationContext
  -> TranslationResult
  -> TwoArgAbs
  -> TcoExpr
  -> Boolean
  -> Maybe TranslationResult
tryLowerArraySum translate ctx resInit foldAbs xs isLeft =
  case matchSumOp foldAbs.p1Lvl foldAbs.p2Lvl foldAbs.body of
    Just OpIntAddKind ->
      let
        resXs = translateValue translate ctx resInit.nextId xs
        sumExpr = PhpNamedCall "\\array_sum" [ resXs.expr ]
        outExpr = case resInit.expr of
          PhpInt 0 -> sumExpr
          initExpr -> PhpBinOp "+" initExpr sumExpr
      in
        Just { stmts: resInit.stmts <> resXs.stmts, expr: outExpr, nextId: resXs.nextId }
    Just OpNumAddKind | isLeft, PhpNumber 0.0 <- resInit.expr ->
      let
        resXs = translateValue translate ctx resInit.nextId xs
      in
        Just
          { stmts: resInit.stmts <> resXs.stmts
          , expr: PhpBinOp "+" (PhpNumber 0.0) (PhpNamedCall "\\array_sum" [ resXs.expr ])
          , nextId: resXs.nextId
          }
    _ -> Nothing

data SumOpKind = OpIntAddKind | OpNumAddKind

matchSumOp :: Level -> Level -> TcoExpr -> Maybe SumOpKind
matchSumOp l1 l2 body = case stripTypedTco body of
  PrimOp (Op2 (OpIntNum OpAdd) a b) | isPairLocals l1 l2 a b -> Just OpIntAddKind
  PrimOp (Op2 (OpNumberNum OpAdd) a b) | isPairLocals l1 l2 a b -> Just OpNumAddKind
  _ -> Nothing

isPairLocals :: Level -> Level -> TcoExpr -> TcoExpr -> Boolean
isPairLocals l1 l2 a b = case stripTypedTco a, stripTypedTco b of
  Local _ la, Local _ lb -> (la == l1 && lb == l2) || (la == l2 && lb == l1)
  _, _ -> false

stripTypedTco :: TcoExpr -> BackendSyntax TcoExpr
stripTypedTco (TcoExpr _ syntax) = case syntax of
  Typed _ inner -> stripTypedTco inner
  _ -> syntax

lowerFoldlArrayVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldlArrayVar translate ctx nextId fn initArg xs =
  let
    resFn = translateValue translate ctx nextId fn
    resInit = translateValue translate ctx resFn.nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign srcVar resXs.expr
          , PhpIf
              (PhpRaw ("!(\\is_array($" <> srcVar <> ") && \\array_is_list($" <> srcVar <> "))"))
              [ PhpAssign accVar
                  ( PhpCall (PhpGlobalVar (Just [ "Data", "Foldable" ]) "foldlArray")
                      [ resFn.expr, PhpVar accVar, PhpVar srcVar ]
                  )
              ]
              [ PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  [ PhpAssign accVar
                      ( PhpCall resFn.expr
                          [ PhpVar accVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                      )
                  , incStmt iVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }

lowerFoldrArray
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldrArray translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
  in
    case tryLowerArraySum translate ctx resInit foldAbs xs false of
      Just sumRes -> sumRes
      Nothing ->
        let
          resXs = translateValue translate ctx resInit.nextId xs
          baseId = resXs.nextId
          accVar = "__al_acc_" <> show baseId
          srcVar = "__al_src_" <> show baseId
          iVar = "__al_i_" <> show baseId
          oldX = localId foldAbs.p1Id foldAbs.p1Lvl
          oldAcc = localId foldAbs.p2Id foldAbs.p2Lvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = (valueContext ctx)
            { boundVars = Map.insert oldAcc accVar (Map.insert oldX xVar ctx.boundVars)
            , scalarRecordVars = Map.delete oldAcc (Map.delete oldX ctx.scalarRecordVars)
            }
          resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign iVar
                    (PhpBinOp "-" (PhpNamedCall "\\count" [ PhpVar srcVar ]) (PhpInt 1))
                , PhpWhile (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
                    ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                        <> resBody.stmts
                        <> [ PhpAssign accVar resBody.expr, decStmt iVar ]
                    )
                ]
          , expr: PhpVar accVar
          , nextId: resBody.nextId
          }

lowerFoldrArrayVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldrArrayVar translate ctx nextId fn initArg xs =
  let
    resFn = translateValue translate ctx nextId fn
    resInit = translateValue translate ctx resFn.nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign srcVar resXs.expr
          , PhpIf
              (PhpRaw ("!(\\is_array($" <> srcVar <> ") && \\array_is_list($" <> srcVar <> "))"))
              [ PhpAssign accVar
                  ( PhpCall (PhpGlobalVar (Just [ "Data", "Foldable" ]) "foldrArray")
                      [ resFn.expr, PhpVar accVar, PhpVar srcVar ]
                  )
              ]
              [ PhpAssign iVar (PhpBinOp "-" (PhpNamedCall "\\count" [ PhpVar srcVar ]) (PhpInt 1))
              , PhpWhile (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
                  [ PhpAssign accVar
                      ( PhpCall resFn.expr
                          [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar), PhpVar accVar ]
                      )
                  , decStmt iVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }
