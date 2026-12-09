-- | Fused single-pass `foldlArray` loop emitters for `mapWithIndex`, `arrayMap`,
-- | and `filterImpl` producers (shared with point-free `composeImpl` fusion).
module Phpurs.CodeGen.Loops.ArrayLoops.FoldFuse
  ( FoldLoopResult
  , emitFoldlArrayMap
  , emitFoldlFilter
  , emitFoldlMapWithIndex
  , emitFoldlMapWithIndexTuple
  ) where

import Prelude

import Data.Map as Map
import Phpurs.CodeGen.Context (TranslationContext, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( incStmt
  , normalizeIterableStmt
  , onlyTupleFields
  , tupleClass
  )
import Phpurs.CodeGen.Loops.Common (OneArgAbs, TwoArgAbs)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.FreeVars (localId)

type FoldLoopResult =
  { stmts :: Array PhpExpr
  , accVar :: String
  , nextId :: Int
  }

emitFoldlMapWithIndexTuple
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndexTuple translate ctx baseId foldAbs initExpr srcExpr =
  if onlyTupleFields foldAbs.p2Lvl foldAbs.body then
    emitFoldlMapWithIndexTupleScalar translate ctx baseId foldAbs initExpr srcExpr
  else
    emitFoldlMapWithIndexTupleBoxed translate ctx baseId foldAbs initExpr srcExpr

emitFoldlMapWithIndexTupleScalar
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndexTupleScalar translate ctx baseId foldAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    elVar = "__al_el_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldTup = localId foldAbs.p2Id foldAbs.p2Lvl
    tupMap = Map.insert "value1" elVar (Map.insert "value0" iVar Map.empty)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.delete oldTup (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.insert oldTup tupMap (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resBody = translateValue translate bodyCtx (baseId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign elVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resBody.stmts
                <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resBody.nextId
    }

emitFoldlMapWithIndexTupleBoxed
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndexTupleBoxed translate ctx baseId foldAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldTup = localId foldAbs.p2Id foldAbs.p2Lvl
    tupVar = oldTup <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldTup tupVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldTup (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign tupVar
                  ( PhpNew tupleClass
                      [ PhpVar iVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                  )
              ]
                <> resBody.stmts
                <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resBody.nextId
    }

emitFoldlMapWithIndex
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndex translate ctx baseId foldAbs mapAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldMapI = localId mapAbs.p1Id mapAbs.p1Lvl
    oldMapX = localId mapAbs.p2Id mapAbs.p2Lvl
    mapXVar = oldMapX <> "_" <> show (baseId + 1)
    mapCtx = (valueContext ctx)
      { boundVars = Map.insert oldMapX mapXVar (Map.insert oldMapI iVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldMapX (Map.delete oldMapI ctx.scalarRecordVars)
      }
    resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldXVar = oldFoldX <> "_" <> show resMap.nextId
    foldCtx = (valueContext ctx)
      { boundVars = Map.insert oldFoldX foldXVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldFoldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign mapXVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resMap.stmts
                <> [ PhpAssign foldXVar resMap.expr ]
                <> resFold.stmts
                <> [ PhpAssign accVar resFold.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }

emitFoldlArrayMap
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> OneArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlArrayMap translate ctx baseId foldAbs mapAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldMapX = localId mapAbs.pId mapAbs.pLvl
    mapXVar = oldMapX <> "_" <> show (baseId + 1)
    mapCtx = (valueContext ctx)
      { boundVars = Map.insert oldMapX mapXVar ctx.boundVars
      , scalarRecordVars = Map.delete oldMapX ctx.scalarRecordVars
      }
    resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldXVar = oldFoldX <> "_" <> show resMap.nextId
    foldCtx = (valueContext ctx)
      { boundVars = Map.insert oldFoldX foldXVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldFoldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign mapXVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resMap.stmts
                <> [ PhpAssign foldXVar resMap.expr ]
                <> resFold.stmts
                <> [ PhpAssign accVar resFold.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }

emitFoldlFilter
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> OneArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlFilter translate ctx baseId foldAbs predAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    elVar = "__al_el_" <> show baseId
    oldPredX = localId predAbs.pId predAbs.pLvl
    predCtx = (valueContext ctx)
      { boundVars = Map.insert oldPredX elVar ctx.boundVars
      , scalarRecordVars = Map.delete oldPredX ctx.scalarRecordVars
      }
    resPred = translateValue translate predCtx (baseId + 1) predAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldCtx = (valueContext ctx)
      { boundVars = Map.insert oldFoldX elVar (Map.insert oldAcc accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldFoldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    resFold = translateValue translate foldCtx resPred.nextId foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign elVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resPred.stmts
                <>
                  [ PhpIf resPred.expr (resFold.stmts <> [ PhpAssign accVar resFold.expr ]) []
                  , incStmt iVar
                  ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }
