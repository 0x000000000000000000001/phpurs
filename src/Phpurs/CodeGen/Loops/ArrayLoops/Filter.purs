-- | Direct PHP `while` loop lowering for array filtering and predicate scans
-- | (`filterImpl`, `mapMaybe`, `anyImpl`, `allImpl`).
module Phpurs.CodeGen.Loops.ArrayLoops.Filter
  ( lowerAnyAll
  , lowerFilter
  , lowerMapMaybe
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (normalizeIterableStmt)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , StepOut
  , bindLoopVar
  , incStmt
  , isCtor0
  , isCtor1
  , justClass
  , matchOneArgAbs
  , pushStmt
  , translatePureStep
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

-- | Lower `Data.Array.filterImpl predAbs xs` into a single `while` loop.
lowerFilter :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerFilter translate ctx nextId predAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldX = localId predAbs.pId predAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    resCond = translateValue translate bodyCtx (baseId + 2) predAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resCond.stmts
                  <> [ PhpIf resCond.expr [ pushStmt outVar (PhpVar xVar) ] [], incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resCond.nextId
    }

-- | Lower `Data.Array.anyImpl` (`isAny = true`) or `allImpl` (`isAny = false`)
-- | with immediate `goto` short-circuit exit on the first witness.
lowerAnyAll
  :: Translate -> TranslationContext -> Int -> Boolean -> OneArgAbs -> TcoExpr -> TranslationResult
lowerAnyAll translate ctx nextId isAny predAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    resVar = "__al_res_" <> show baseId
    iVar = "__al_i_" <> show baseId
    doneLabel = "al_bool_done_" <> show baseId
    oldX = localId predAbs.pId predAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    resCond = translateValue translate bodyCtx (baseId + 2) predAbs.body
    checkCond = if isAny then resCond.expr else PhpUnaryOp "!" resCond.expr
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign resVar (PhpBoolean (not isAny))
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resCond.stmts
                  <>
                    [ PhpIf checkCond [ PhpAssign resVar (PhpBoolean isAny), PhpGoto doneLabel ] []
                    , incStmt iVar
                    ]
              )
          , PhpLabel doneLabel
          ]
    , expr: PhpVar resVar
    , nextId: resCond.nextId
    }

-- | Lower `Data.Array.mapMaybe fn xs`, deforesting inline `Just`/`Nothing`
-- | leaves when `fn` is a 1-arg abstraction.
lowerMapMaybe :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerMapMaybe translate ctx nextId fn xs = case matchOneArgAbs fn of
  Just abs1 -> lowerMapMaybeInline translate ctx nextId abs1 xs
  Nothing -> lowerMapMaybeDynamic translate ctx nextId fn xs

lowerMapMaybeInline
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerMapMaybeInline translate ctx nextId abs1 xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    nextLabel = "al_mm_next_" <> show baseId
    oldX = localId abs1.pId abs1.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    stepRes = translatePureStep translate bodyCtx (baseId + 2)
      (\c nid e -> translateMapMaybeLeaf translate c outVar nextLabel nid e)
      abs1.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> stepRes.stmts
                  <> [ PhpLabel nextLabel, incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: stepRes.nextId
    }

lowerMapMaybeDynamic
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerMapMaybeDynamic translate ctx nextId fn xs =
  let
    resFn = translateValue translate ctx nextId fn
    resXs = translateValue translate ctx resFn.nextId xs
    baseId = resXs.nextId
    fnVar = "__al_fn_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    mVar = "__al_m_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resXs.stmts <>
          [ PhpAssign fnVar resFn.expr
          , PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ PhpAssign mVar
                  (PhpCall (PhpVar fnVar) [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
              , PhpIf (PhpInstanceOf (PhpVar mVar) justClass)
                  [ pushStmt outVar (PhpPropertyAccess (PhpVar mVar) "value0") ]
                  []
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

translateMapMaybeLeaf
  :: Translate -> TranslationContext -> String -> String -> Int -> TcoExpr -> StepOut
translateMapMaybeLeaf translate ctx outVar nextLabel nextId expr
  | isCtor0 "Data.Maybe" "Nothing" expr =
      { stmts: [ PhpGoto nextLabel ], nextId }
  | Just inner <- isCtor1 "Data.Maybe" "Just" expr =
      let
        res = translateValue translate ctx nextId inner
      in
        { stmts: res.stmts <> [ pushStmt outVar res.expr, PhpGoto nextLabel ]
        , nextId: res.nextId
        }
  | otherwise =
      let
        res = translateValue translate ctx nextId expr
        mVar = "__al_mm_" <> show res.nextId
      in
        { stmts:
            res.stmts <>
              [ PhpAssign mVar res.expr
              , PhpIf (PhpInstanceOf (PhpVar mVar) justClass)
                  [ pushStmt outVar (PhpPropertyAccess (PhpVar mVar) "value0") ]
                  []
              , PhpGoto nextLabel
              ]
        , nextId: res.nextId + 1
        }
