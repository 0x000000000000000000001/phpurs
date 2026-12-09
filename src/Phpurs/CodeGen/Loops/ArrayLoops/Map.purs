-- | Direct PHP `while` loop lowering for `arrayMap` (with map-map fusion) and
-- | `mapWithIndexArray`.
module Phpurs.CodeGen.Loops.ArrayLoops.Map
  ( lowerArrayMap
  , lowerArrayMapVar
  , lowerMapWithIndex
  , lowerMapWithIndexTuple
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( incStmt
  , matchCall2
  , normalizeIterableStmt
  , pushStmt
  , tupleClass
  )
import Phpurs.CodeGen.Loops.Common (OneArgAbs, TwoArgAbs, matchOneArgAbs)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

lowerArrayMap
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerArrayMap translate ctx nextId outerAbs xs =
  case matchCall2 "Data.Functor" "arrayMap" xs of
    Just { a: innerFn, b: innerXs }
      | Just innerAbs <- matchOneArgAbs innerFn ->
          lowerFusedMapMap translate ctx nextId outerAbs innerAbs innerXs
    _ ->
      let
        resXs = translateValue translate ctx nextId xs
        baseId = resXs.nextId
        srcVar = "__al_src_" <> show baseId
        lenVar = "__al_len_" <> show baseId
        outVar = "__al_out_" <> show baseId
        iVar = "__al_i_" <> show baseId
        oldP = localId outerAbs.pId outerAbs.pLvl
        pVar = oldP <> "_" <> show (baseId + 1)
        bodyCtx = (valueContext ctx)
          { boundVars = Map.insert oldP pVar ctx.boundVars
          , scalarRecordVars = Map.delete oldP ctx.scalarRecordVars
          }
        resBody = translateValue translate bodyCtx (baseId + 2) outerAbs.body
      in
        { stmts:
            resXs.stmts <>
              [ PhpAssign srcVar resXs.expr
              , normalizeIterableStmt srcVar
              , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign outVar (PhpArray [])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  ( [ PhpAssign pVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                      <> resBody.stmts
                      <> [ pushStmt outVar resBody.expr, incStmt iVar ]
                  )
              ]
        , expr: PhpVar outVar
        , nextId: resBody.nextId
        }

lowerFusedMapMap
  :: Translate
  -> TranslationContext
  -> Int
  -> OneArgAbs
  -> OneArgAbs
  -> TcoExpr
  -> TranslationResult
lowerFusedMapMap translate ctx nextId outerAbs innerAbs innerXs =
  let
    resXs = translateValue translate ctx nextId innerXs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldIn = localId innerAbs.pId innerAbs.pLvl
    inVar = oldIn <> "_" <> show (baseId + 1)
    inCtx = (valueContext ctx)
      { boundVars = Map.insert oldIn inVar ctx.boundVars
      , scalarRecordVars = Map.delete oldIn ctx.scalarRecordVars
      }
    resIn = translateValue translate inCtx (baseId + 2) innerAbs.body
    oldOut = localId outerAbs.pId outerAbs.pLvl
    outP = oldOut <> "_" <> show resIn.nextId
    outCtx = (valueContext ctx)
      { boundVars = Map.insert oldOut outP ctx.boundVars
      , scalarRecordVars = Map.delete oldOut ctx.scalarRecordVars
      }
    resOut = translateValue translate outCtx (resIn.nextId + 1) outerAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign inVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resIn.stmts
                  <> [ PhpAssign outP resIn.expr ]
                  <> resOut.stmts
                  <> [ pushStmt outVar resOut.expr, incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resOut.nextId
    }

lowerArrayMapVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerArrayMapVar translate ctx nextId fn xs =
  let
    resFn = translateValue translate ctx nextId fn
    resXs = translateValue translate ctx resFn.nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar (PhpCall resFn.expr [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

lowerMapWithIndex
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TranslationResult
lowerMapWithIndex translate ctx nextId abs2 xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldI = localId abs2.p1Id abs2.p1Lvl
    oldX = localId abs2.p2Id abs2.p2Lvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar (Map.insert oldI iVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldX (Map.delete oldI ctx.scalarRecordVars)
      }
    resBody = translateValue translate bodyCtx (baseId + 2) abs2.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resBody.stmts
                  <> [ pushStmt outVar resBody.expr, incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resBody.nextId
    }

lowerMapWithIndexTuple
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerMapWithIndexTuple translate ctx nextId xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar
                  (PhpNew tupleClass [ PhpVar iVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }
