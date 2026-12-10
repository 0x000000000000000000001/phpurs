-- | Direct PHP `while` loop lowering and deforestation for
-- | `Data.Unfoldable.unfoldrArrayImpl`, eliminating per-element `Maybe`/`Tuple`
-- | boxes and helper closure dispatches (`isNothing`/`fromJust`/`fst`/`snd`).
module Phpurs.CodeGen.Loops.ArrayLoops.Unfold
  ( isStandardUnfoldHelpers
  , lowerUnfoldrArray
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (pushStmt)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , failMsgStmt
  , flattenAnyCall
  , isLocalTco
  , isQualified
  , justClass
  , matchOneArgAbs
  , peelTco
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

isStandardUnfoldHelpers :: TcoExpr -> TcoExpr -> TcoExpr -> TcoExpr -> Boolean
isStandardUnfoldHelpers isNoth fromJ fstE sndE =
  isQualified "Data.Maybe" "isNothing" isNoth
    && isStandardFromJust fromJ
    && isQualified "Data.Tuple" "fst" fstE
    && isQualified "Data.Tuple" "snd" sndE

isStandardFromJust :: TcoExpr -> Boolean
isStandardFromJust expr
  | isQualified "Data.Maybe" "fromJust" expr = true
  | Just abs1 <- matchOneArgAbs expr = case peelTco abs1.body of
      Branch pairs def -> case NEA.toArray pairs, peelTco def of
        [ Pair cond body ], Fail _ ->
          isJustTag abs1.pLvl cond && isJustField0 abs1.pLvl body
        _, _ -> false
      _ -> false
  | otherwise = false

isJustTag :: Level -> TcoExpr -> Boolean
isJustTag lvl e = case peelTco e of
  PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just"))) arg) ->
    isLocalTco lvl arg
  _ -> false

isJustField0 :: Level -> TcoExpr -> Boolean
isJustField0 lvl e = case peelTco e of
  Accessor arg
    (GetCtorField (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _ _ 0) ->
    isLocalTco lvl arg
  _ -> false

type UnfoldTarget =
  { stateVar :: String
  , outVar :: String
  , nextLabel :: String
  , doneLabel :: String
  }

lowerUnfoldrArray
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerUnfoldrArray translate ctx nextId fn seed =
  let
    resSeed = translateValue translate ctx nextId seed
    baseId = resSeed.nextId
    target =
      { stateVar: "__uf_s_" <> show baseId
      , outVar: "__uf_out_" <> show baseId
      , nextLabel: "uf_next_" <> show baseId
      , doneLabel: "uf_done_" <> show baseId
      }
  in
    case matchOneArgAbs fn of
      Just abs1 -> lowerUnfoldInline translate ctx target baseId resSeed abs1
      Nothing -> lowerUnfoldDynamic translate ctx target baseId resSeed fn

lowerUnfoldInline
  :: Translate
  -> TranslationContext
  -> UnfoldTarget
  -> Int
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
lowerUnfoldInline translate ctx target baseId resSeed abs1 =
  let
    oldS = localId abs1.pId abs1.pLvl
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldS target.stateVar ctx.boundVars
      , scalarRecordVars = Map.delete oldS ctx.scalarRecordVars
      }
    stepRes = translateUnfoldStep translate bodyCtx target (baseId + 1) abs1.body
  in
    { stmts:
        resSeed.stmts <>
          [ PhpAssign target.outVar (PhpArray [])
          , PhpAssign target.stateVar resSeed.expr
          , PhpWhile (PhpBoolean true) (stepRes.stmts <> [ PhpLabel target.nextLabel ])
          , PhpLabel target.doneLabel
          ]
    , expr: PhpVar target.outVar
    , nextId: stepRes.nextId
    }

lowerUnfoldDynamic
  :: Translate
  -> TranslationContext
  -> UnfoldTarget
  -> Int
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
lowerUnfoldDynamic translate ctx target baseId resSeed fn =
  let
    resFn = translateValue translate ctx (baseId + 1) fn
    isGlobalFn = case resFn.expr of
      PhpGlobalVar _ _ -> true
      _ -> false
    fnVar = "__uf_fn_" <> show resFn.nextId
    mVar = "__uf_m_" <> show resFn.nextId
    tVar = "__uf_t_" <> show resFn.nextId
    fnAssign = if isGlobalFn then [] else [ PhpAssign fnVar resFn.expr ]
    stepCall =
      if isGlobalFn then PhpCall resFn.expr [ PhpVar target.stateVar ]
      else PhpCall (PhpVar fnVar) [ PhpVar target.stateVar ]
  in
    { stmts:
        resSeed.stmts <> resFn.stmts <> fnAssign <>
          [ PhpAssign target.outVar (PhpArray [])
          , PhpAssign target.stateVar resSeed.expr
          , PhpWhile (PhpBoolean true)
              [ PhpAssign mVar stepCall
              , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar mVar) justClass))
                  [ PhpGoto target.doneLabel ]
                  []
              , PhpAssign tVar (PhpPropertyAccess (PhpVar mVar) "value0")
              , pushStmt target.outVar (PhpPropertyAccess (PhpVar tVar) "value0")
              , PhpAssign target.stateVar (PhpPropertyAccess (PhpVar tVar) "value1")
              ]
          , PhpLabel target.doneLabel
          ]
    , expr: PhpVar target.outVar
    , nextId: resFn.nextId + 1
    }

translateUnfoldStep
  :: Translate
  -> TranslationContext
  -> UnfoldTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateUnfoldStep translate ctx target nextId expr = case peelTco expr of
  Let ident lvl val body ->
    if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
      translateUnfoldStep translate ctx target nextId body
    else
      let
        oldName = localId ident lvl
        varName = oldName <> "_" <> show nextId
        resVal = translateValue translate ctx nextId val
        newCtx = ctx
          { boundVars = Map.insert oldName varName ctx.boundVars
          , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
          }
        resBody = translateUnfoldStep translate newCtx target (resVal.nextId + 1) body
      in
        { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
        , nextId: resBody.nextId
        }
  Branch pairs def ->
    let
      acc = foldl
        ( \a (Pair condExpr branchBody) ->
            let
              resCond = translateValue translate ctx a.nextId condExpr
              resB = translateUnfoldStep translate ctx target resCond.nextId branchBody
            in
              { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
              , nextId: resB.nextId
              }
        )
        { stmts: [], nextId }
        (NEA.toArray pairs)
      resDef = translateUnfoldStep translate ctx target acc.nextId def
    in
      { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  _ ->
    translateUnfoldLeaf translate ctx target nextId expr

matchJustArg :: TcoExpr -> Maybe TcoExpr
matchJustArg e = case peelTco e of
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _ [ Tuple _ v ] ->
    Just v
  _ -> case flattenAnyCall e of
    Tuple head [ v ] | isQualified "Data.Maybe" "Just" head -> Just v
    _ -> Nothing

isNothingVal :: TcoExpr -> Boolean
isNothingVal e = case peelTco e of
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
  _ -> isQualified "Data.Maybe" "Nothing" e

matchTupleArgs :: TcoExpr -> Maybe { fst :: TcoExpr, snd :: TcoExpr }
matchTupleArgs e = case peelTco e of
  CtorSaturated (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")) _ _ _
    [ Tuple _ a, Tuple _ b ] -> Just { fst: a, snd: b }
  _ -> case flattenAnyCall e of
    Tuple head [ a, b ] | isQualified "Data.Tuple" "Tuple" head -> Just { fst: a, snd: b }
    _ -> Nothing

translateUnfoldLeaf
  :: Translate
  -> TranslationContext
  -> UnfoldTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateUnfoldLeaf translate ctx target nextId expr
  | isNothingVal expr =
      { stmts: [ PhpGoto target.doneLabel ], nextId }
  | Just inner <- matchJustArg expr = case matchTupleArgs inner of
      Just { fst, snd } ->
        let
          resFst = translateValue translate ctx nextId fst
          resSnd = translateValue translate ctx resFst.nextId snd
        in
          { stmts:
              resFst.stmts <> resSnd.stmts <>
                [ pushStmt target.outVar resFst.expr
                , PhpAssign target.stateVar resSnd.expr
                , PhpGoto target.nextLabel
                ]
          , nextId: resSnd.nextId
          }
      Nothing ->
        let
          resT = translateValue translate ctx nextId inner
          tVar = "__uf_t_" <> show resT.nextId
        in
          { stmts:
              resT.stmts <>
                [ PhpAssign tVar resT.expr
                , pushStmt target.outVar (PhpPropertyAccess (PhpVar tVar) "value0")
                , PhpAssign target.stateVar (PhpPropertyAccess (PhpVar tVar) "value1")
                , PhpGoto target.nextLabel
                ]
          , nextId: resT.nextId + 1
          }
  | otherwise =
      let
        resM = translateValue translate ctx nextId expr
        mVar = "__uf_m_" <> show resM.nextId
        tVar = "__uf_t_" <> show resM.nextId
      in
        { stmts:
            resM.stmts <>
              [ PhpAssign mVar resM.expr
              , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar mVar) justClass))
                  [ PhpGoto target.doneLabel ]
                  []
              , PhpAssign tVar (PhpPropertyAccess (PhpVar mVar) "value0")
              , pushStmt target.outVar (PhpPropertyAccess (PhpVar tVar) "value0")
              , PhpAssign target.stateVar (PhpPropertyAccess (PhpVar tVar) "value1")
              , PhpGoto target.nextLabel
              ]
        , nextId: resM.nextId + 1
        }
