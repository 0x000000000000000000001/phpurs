-- | Direct PHP lowering for `Data.Enum.enumFromTo` (arrays and lists) and
-- | single-pass `Data.List` `map`/`filter` loops.
module Phpurs.CodeGen.Loops.ArrayLoops.List
  ( lowerEnumFromToIntArray
  , lowerEnumFromToIntList
  , lowerListFilter
  , lowerListMap
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( consClass
  , decStmt
  , incStmt
  , matchCall2
  , nilInstance
  )
import Phpurs.CodeGen.Loops.Common (OneArgAbs, matchOneArgAbs)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

lowerEnumFromToIntArray
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerEnumFromToIntArray translate ctx nextId lo hi =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
  in
    { stmts: resLo.stmts <> resHi.stmts
    , expr: PhpNamedCall "\\range" [ resLo.expr, resHi.expr ]
    , nextId: resHi.nextId
    }

lowerEnumFromToIntList
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerEnumFromToIntList translate ctx nextId lo hi =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
    baseId = resHi.nextId
    loVar = "__ef_lo_" <> show baseId
    hiVar = "__ef_hi_" <> show baseId
    curVar = "__ef_cur_" <> show baseId
    accVar = "__ef_acc_" <> show baseId
  in
    { stmts:
        resLo.stmts <> resHi.stmts <>
          [ PhpAssign loVar resLo.expr
          , PhpAssign hiVar resHi.expr
          , PhpAssign accVar nilInstance
          , PhpIf (PhpBinOp "<=" (PhpVar loVar) (PhpVar hiVar))
              [ PhpAssign curVar (PhpVar hiVar)
              , PhpWhile (PhpBinOp ">=" (PhpVar curVar) (PhpVar loVar))
                  [ PhpAssign accVar (PhpNew consClass [ PhpVar curVar, PhpVar accVar ])
                  , decStmt curVar
                  ]
              ]
              [ PhpAssign curVar (PhpVar hiVar)
              , PhpWhile (PhpBinOp "<=" (PhpVar curVar) (PhpVar loVar))
                  [ PhpAssign accVar (PhpNew consClass [ PhpVar curVar, PhpVar accVar ])
                  , incStmt curVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }

lowerListMap
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListMap translate ctx nextId mapAbs xs =
  case matchCall2 "Data.List" "filter" xs of
    Just { a: predFn, b: innerXs } | Just predAbs <- matchOneArgAbs predFn ->
      lowerListMapFilter translate ctx nextId mapAbs predAbs innerXs
    _ ->
      lowerListMapPlain translate ctx nextId mapAbs xs

appendConsNode :: String -> String -> PhpExpr -> Array PhpExpr
appendConsNode nodeVar tailVar valExpr =
  [ PhpAssign nodeVar (PhpNew consClass [ valExpr, nilInstance ])
  , PhpAssignExpr (PhpPropertyAccess (PhpVar tailVar) "value1") (PhpVar nodeVar)
  , PhpAssign tailVar (PhpVar nodeVar)
  ]

lowerListMapFilter
  :: Translate
  -> TranslationContext
  -> Int
  -> OneArgAbs
  -> OneArgAbs
  -> TcoExpr
  -> TranslationResult
lowerListMapFilter translate ctx nextId mapAbs predAbs innerXs =
  let
    resXs = translateValue translate ctx nextId innerXs
    baseId = resXs.nextId
    curVar = "__ll_cur_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    elVar = "__ll_el_" <> show baseId
    oldP = localId predAbs.pId predAbs.pLvl
    predCtx = (valueContext ctx)
      { boundVars = Map.insert oldP elVar ctx.boundVars
      , scalarRecordVars = Map.delete oldP ctx.scalarRecordVars
      }
    resPred = translateValue translate predCtx (baseId + 1) predAbs.body
    oldM = localId mapAbs.pId mapAbs.pLvl
    mapCtx = (valueContext ctx)
      { boundVars = Map.insert oldM elVar ctx.boundVars
      , scalarRecordVars = Map.delete oldM ctx.scalarRecordVars
      }
    resMap = translateValue translate mapCtx resPred.nextId mapAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign curVar resXs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign elVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resPred.stmts
                  <>
                    [ PhpIf resPred.expr
                        (resMap.stmts <> appendConsNode nodeVar tailVar resMap.expr)
                        []
                    , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                    ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resMap.nextId
    }

lowerListMapPlain
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListMapPlain translate ctx nextId mapAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    curVar = "__ll_cur_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    oldX = localId mapAbs.pId mapAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    resBody = translateValue translate bodyCtx (baseId + 2) mapAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign curVar resXs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resBody.stmts
                  <> appendConsNode nodeVar tailVar resBody.expr
                  <> [ PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1") ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resBody.nextId
    }

lowerListFilter
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListFilter translate ctx nextId predAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    curVar = "__ll_cur_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    oldX = localId predAbs.pId predAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    resCond = translateValue translate bodyCtx (baseId + 2) predAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign curVar resXs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resCond.stmts
                  <>
                    [ PhpIf resCond.expr
                        (appendConsNode nodeVar tailVar (PhpVar xVar))
                        []
                    , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                    ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resCond.nextId
    }
