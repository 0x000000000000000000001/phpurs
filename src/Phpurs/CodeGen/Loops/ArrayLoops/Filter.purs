-- | Direct PHP `while` loop lowering for array filtering and predicate scans
-- | (`filterImpl`, `mapMaybe`, `anyImpl`, `allImpl`).
module Phpurs.CodeGen.Loops.ArrayLoops.Filter
  ( lowerAnyAll
  , lowerFilter
  , lowerMapMaybe
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (incStmt, normalizeIterableStmt, pushStmt)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , failMsgStmt
  , justClass
  , matchOneArgAbs
  , peelTco
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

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
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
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
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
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
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    stepRes = translateMapMaybeStep translate bodyCtx outVar nextLabel (baseId + 2) abs1.body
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

translateMapMaybeStep
  :: Translate
  -> TranslationContext
  -> String
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateMapMaybeStep translate ctx outVar nextLabel nextId expr = case peelTco expr of
  Let ident lvl val body ->
    translateMapMaybeLet translate ctx outVar nextLabel nextId ident lvl val body
  Branch pairs def ->
    translateMapMaybeBranch translate ctx outVar nextLabel nextId pairs def
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] ->
    { stmts: [ PhpGoto nextLabel ], nextId }
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
    [ Tuple _ inner ] ->
    let
      res = translateValue translate ctx nextId inner
    in
      { stmts: res.stmts <> [ pushStmt outVar res.expr, PhpGoto nextLabel ]
      , nextId: res.nextId
      }
  _ ->
    translateMapMaybeDynamic translate ctx outVar nextLabel nextId expr

translateMapMaybeLet
  :: Translate
  -> TranslationContext
  -> String
  -> String
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateMapMaybeLet translate ctx outVar nextLabel nextId ident lvl val body =
  if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
    translateMapMaybeStep translate ctx outVar nextLabel nextId body
  else
    let
      oldName = localId ident lvl
      varName = oldName <> "_" <> show nextId
      resVal = translateValue translate ctx nextId val
      newCtx = ctx
        { boundVars = Map.insert oldName varName ctx.boundVars
        , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
        }
      resBody = translateMapMaybeStep translate newCtx outVar nextLabel (resVal.nextId + 1) body
    in
      { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
      , nextId: resBody.nextId
      }

translateMapMaybeBranch
  :: Translate
  -> TranslationContext
  -> String
  -> String
  -> Int
  -> NEA.NonEmptyArray (Pair TcoExpr)
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateMapMaybeBranch translate ctx outVar nextLabel nextId pairs def =
  let
    acc = foldl
      ( \a (Pair condExpr branchBody) ->
          let
            resCond = translateValue translate ctx a.nextId condExpr
            resB = translateMapMaybeStep translate ctx outVar nextLabel resCond.nextId branchBody
          in
            { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
            , nextId: resB.nextId
            }
      )
      { stmts: [], nextId }
      (NEA.toArray pairs)
    resDef = translateMapMaybeStep translate ctx outVar nextLabel acc.nextId def
  in
    { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }

translateMapMaybeDynamic
  :: Translate
  -> TranslationContext
  -> String
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateMapMaybeDynamic translate ctx outVar nextLabel nextId expr =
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
