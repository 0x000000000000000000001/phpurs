-- | Direct PHP `while` loop lowering for `Data.List.zipWith` and `foldl` over
-- | `Data.List` (including fusion with `zipWith` and `listMap`).
module Phpurs.CodeGen.Loops.ArrayLoops.ListFold
  ( lowerListFoldl
  , lowerListZipWith
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( appendConsNode
  , consClass
  , matchCall2
  , matchCall3
  , nilInstance
  )
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , TwoArgAbs
  , bindLoopVar
  , bindLoopVars
  , matchOneArgAbs
  , matchTwoArgAbs
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

bothConsCond :: String -> String -> PhpExpr
bothConsCond curA curB =
  PhpBinOp "&&"
    (PhpInstanceOf (PhpVar curA) consClass)
    (PhpInstanceOf (PhpVar curB) consClass)

-- | Lower `Data.List.zipWith` into a single forward pass with a dummy sentinel.
lowerListZipWith
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerListZipWith translate ctx nextId zipAbs xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
    curA = "__ll_ca_" <> show baseId
    curB = "__ll_cb_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    oldA = localId zipAbs.p1Id zipAbs.p1Lvl
    oldB = localId zipAbs.p2Id zipAbs.p2Lvl
    aVar = oldA <> "_" <> show (baseId + 1)
    bVar = oldB <> "_" <> show (baseId + 2)
    bodyCtx = bindLoopVars [ Tuple oldA aVar, Tuple oldB bVar ] (valueContext ctx)
    resBody = translateValue translate bodyCtx (baseId + 3) zipAbs.body
  in
    { stmts:
        resXs.stmts <> resYs.stmts <>
          [ PhpAssign curA resXs.expr
          , PhpAssign curB resYs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (bothConsCond curA curB)
              ( [ PhpAssign aVar (PhpPropertyAccess (PhpVar curA) "value0")
                , PhpAssign bVar (PhpPropertyAccess (PhpVar curB) "value0")
                ]
                  <> resBody.stmts
                  <> appendConsNode nodeVar tailVar resBody.expr
                  <>
                    [ PhpAssign curA (PhpPropertyAccess (PhpVar curA) "value1")
                    , PhpAssign curB (PhpPropertyAccess (PhpVar curB) "value1")
                    ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resBody.nextId
    }

-- | Lower `Data.List.Types.foldableList.foldl`, fusing `zipWith` and `listMap`
-- | producers into a single traversal.
lowerListFoldl
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerListFoldl translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
  in
    case matchCall3 "Data.List" "zipWith" xs of
      Just { a: zipFn, b: xsA, c: xsB } | Just zipAbs <- matchTwoArgAbs zipFn ->
        lowerListFoldlZipWith translate ctx resInit foldAbs zipAbs xsA xsB
      _ -> case matchCall2 "Data.List.Types" "listMap" xs of
        Just { a: mapFn, b: srcList } | Just mapAbs <- matchOneArgAbs mapFn ->
          lowerListFoldlMap translate ctx resInit foldAbs mapAbs srcList
        _ ->
          lowerListFoldlPlain translate ctx resInit foldAbs xs

lowerListFoldlZipWith
  :: Translate
  -> TranslationContext
  -> TranslationResult
  -> TwoArgAbs
  -> TwoArgAbs
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerListFoldlZipWith translate ctx resInit foldAbs zipAbs xsA xsB =
  let
    resA = translateValue translate ctx resInit.nextId xsA
    resB = translateValue translate ctx resA.nextId xsB
    baseId = resB.nextId
    accVar = "__ll_acc_" <> show baseId
    curA = "__ll_ca_" <> show baseId
    curB = "__ll_cb_" <> show baseId
    oldA = localId zipAbs.p1Id zipAbs.p1Lvl
    oldB = localId zipAbs.p2Id zipAbs.p2Lvl
    aVar = oldA <> "_" <> show (baseId + 1)
    bVar = oldB <> "_" <> show (baseId + 2)
    zipCtx = bindLoopVars [ Tuple oldA aVar, Tuple oldB bVar ] (valueContext ctx)
    resZip = translateValue translate zipCtx (baseId + 3) zipAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldX = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show resZip.nextId
    foldCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldX xVar ] (valueContext ctx)
    resFold = translateValue translate foldCtx (resZip.nextId + 1) foldAbs.body
  in
    { stmts:
        resInit.stmts <> resA.stmts <> resB.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign curA resA.expr
          , PhpAssign curB resB.expr
          , PhpWhile (bothConsCond curA curB)
              ( [ PhpAssign aVar (PhpPropertyAccess (PhpVar curA) "value0")
                , PhpAssign bVar (PhpPropertyAccess (PhpVar curB) "value0")
                ]
                  <> resZip.stmts
                  <> [ PhpAssign xVar resZip.expr ]
                  <> resFold.stmts
                  <>
                    [ PhpAssign accVar resFold.expr
                    , PhpAssign curA (PhpPropertyAccess (PhpVar curA) "value1")
                    , PhpAssign curB (PhpPropertyAccess (PhpVar curB) "value1")
                    ]
              )
          ]
    , expr: PhpVar accVar
    , nextId: resFold.nextId
    }

lowerListFoldlMap
  :: Translate
  -> TranslationContext
  -> TranslationResult
  -> TwoArgAbs
  -> OneArgAbs
  -> TcoExpr
  -> TranslationResult
lowerListFoldlMap translate ctx resInit foldAbs mapAbs srcList =
  let
    resXs = translateValue translate ctx resInit.nextId srcList
    baseId = resXs.nextId
    accVar = "__ll_acc_" <> show baseId
    curVar = "__ll_cur_" <> show baseId
    oldM = localId mapAbs.pId mapAbs.pLvl
    mVar = oldM <> "_" <> show (baseId + 1)
    mapCtx = bindLoopVar oldM mVar (valueContext ctx)
    resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldX = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show resMap.nextId
    foldCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldX xVar ] (valueContext ctx)
    resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
  in
    { stmts:
        resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign curVar resXs.expr
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign mVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resMap.stmts
                  <> [ PhpAssign xVar resMap.expr ]
                  <> resFold.stmts
                  <>
                    [ PhpAssign accVar resFold.expr
                    , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                    ]
              )
          ]
    , expr: PhpVar accVar
    , nextId: resFold.nextId
    }

lowerListFoldlPlain
  :: Translate
  -> TranslationContext
  -> TranslationResult
  -> TwoArgAbs
  -> TcoExpr
  -> TranslationResult
lowerListFoldlPlain translate ctx resInit foldAbs xs =
  let
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__ll_acc_" <> show baseId
    curVar = "__ll_cur_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldX = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldX xVar ] (valueContext ctx)
    resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
  in
    { stmts:
        resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign curVar resXs.expr
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resBody.stmts
                  <>
                    [ PhpAssign accVar resBody.expr
                    , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                    ]
              )
          ]
    , expr: PhpVar accVar
    , nextId: resBody.nextId
    }
