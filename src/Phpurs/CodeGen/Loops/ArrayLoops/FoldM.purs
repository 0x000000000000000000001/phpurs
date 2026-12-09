-- | Direct PHP `while` loop lowering for pure `Data.Foldable.foldM` over arrays
-- | (`Either`, `Maybe`, and `Identity` monads) with short-circuit exits.
module Phpurs.CodeGen.Loops.ArrayLoops.FoldM
  ( module FoldMReexport
  , lowerFoldMArray
  , matchFoldMKind
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Fold (lowerFoldlArray, lowerFoldlArrayVar)
import Phpurs.CodeGen.Loops.ArrayLoops.FoldMStep (FoldMKind(..)) as FoldMReexport
import Phpurs.CodeGen.Loops.ArrayLoops.FoldMStep (FoldMKind(..), translateFoldMStep)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (incStmt)
import Phpurs.CodeGen.Loops.Common
  ( TwoArgAbs
  , isQualified
  , justClass
  , leftClass
  , matchTwoArgAbs
  , nothingClass
  , nothingInstance
  , rightClass
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

type FoldMLoopVars =
  { baseId :: Int
  , accVar :: String
  , srcVar :: String
  , lenVar :: String
  , iVar :: String
  , resVar :: String
  , nextLabel :: String
  , doneLabel :: String
  }

matchFoldMKind :: TcoExpr -> Maybe FoldMKind
matchFoldMKind expr
  | isQualified "Data.Either" "monadEither" expr = Just FoldMEither
  | isQualified "Data.Maybe" "monadMaybe" expr = Just FoldMMaybe
  | isQualified "Data.Identity" "monadIdentity" expr = Just FoldMIdentity
  | otherwise = Nothing

wrapFoldMSuccess :: FoldMKind -> PhpExpr -> PhpExpr
wrapFoldMSuccess mKind v = case mKind of
  FoldMEither -> PhpNew rightClass [ v ]
  FoldMMaybe -> PhpNew justClass [ v ]
  FoldMIdentity -> v

lowerFoldMArray
  :: Translate
  -> TranslationContext
  -> Int
  -> FoldMKind
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerFoldMArray translate ctx nextId FoldMIdentity fn initArg xs =
  case matchTwoArgAbs fn of
    Just abs2 -> lowerFoldlArray translate ctx nextId abs2 initArg xs
    Nothing -> lowerFoldlArrayVar translate ctx nextId fn initArg xs
lowerFoldMArray translate ctx nextId mKind fn initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    vars =
      { baseId
      , accVar: "__fm_acc_" <> show baseId
      , srcVar: "__fm_src_" <> show baseId
      , lenVar: "__fm_len_" <> show baseId
      , iVar: "__fm_i_" <> show baseId
      , resVar: "__fm_res_" <> show baseId
      , nextLabel: "fm_next_" <> show baseId
      , doneLabel: "fm_done_" <> show baseId
      }
  in
    case matchTwoArgAbs fn of
      Just abs2 -> lowerFoldMArrayInline translate ctx mKind vars resInit resXs abs2
      Nothing -> lowerFoldMArrayDynamic translate ctx mKind vars resInit resXs fn

lowerFoldMArrayInline
  :: Translate
  -> TranslationContext
  -> FoldMKind
  -> FoldMLoopVars
  -> TranslationResult
  -> TranslationResult
  -> TwoArgAbs
  -> TranslationResult
lowerFoldMArrayInline translate ctx mKind vars resInit resXs abs2 =
  let
    oldAcc = localId abs2.p1Id abs2.p1Lvl
    oldX = localId abs2.p2Id abs2.p2Lvl
    xVar = oldX <> "_" <> show (vars.baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar (Map.insert oldAcc vars.accVar ctx.boundVars)
      , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
      }
    target =
      { mKind
      , accVar: vars.accVar
      , resVar: vars.resVar
      , nextLabel: vars.nextLabel
      , doneLabel: vars.doneLabel
      }
    stepRes = translateFoldMStep translate bodyCtx target (vars.baseId + 2) abs2.body
  in
    { stmts:
        resInit.stmts <> resXs.stmts <>
          [ PhpAssign vars.accVar resInit.expr
          , PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpAssign vars.resVar PhpNull
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar)) ]
                  <> stepRes.stmts
                  <> [ PhpLabel vars.nextLabel, incStmt vars.iVar ]
              )
          , PhpAssign vars.resVar (wrapFoldMSuccess mKind (PhpVar vars.accVar))
          , PhpLabel vars.doneLabel
          ]
    , expr: PhpVar vars.resVar
    , nextId: stepRes.nextId
    }

lowerFoldMArrayDynamic
  :: Translate
  -> TranslationContext
  -> FoldMKind
  -> FoldMLoopVars
  -> TranslationResult
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
lowerFoldMArrayDynamic translate ctx mKind vars resInit resXs fn =
  let
    resFn = translateValue translate ctx (vars.baseId + 1) fn
    fnVar = "__fm_fn_" <> show resFn.nextId
    stepVar = "__fm_step_" <> show resFn.nextId
    dispatch = foldMDynamicDispatch mKind stepVar vars.accVar vars.resVar vars.doneLabel
  in
    { stmts:
        resInit.stmts <> resXs.stmts <> resFn.stmts <>
          [ PhpAssign fnVar resFn.expr
          , PhpAssign vars.accVar resInit.expr
          , PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpAssign vars.resVar PhpNull
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              ( [ PhpAssign stepVar
                    ( PhpCall (PhpVar fnVar)
                        [ PhpVar vars.accVar
                        , PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar)
                        ]
                    )
                ]
                  <> dispatch
                  <> [ incStmt vars.iVar ]
              )
          , PhpAssign vars.resVar (wrapFoldMSuccess mKind (PhpVar vars.accVar))
          , PhpLabel vars.doneLabel
          ]
    , expr: PhpVar vars.resVar
    , nextId: resFn.nextId + 1
    }

foldMDynamicDispatch :: FoldMKind -> String -> String -> String -> String -> Array PhpExpr
foldMDynamicDispatch mKind stepVar accVar resVar doneLabel = case mKind of
  FoldMEither ->
    [ PhpIf (PhpInstanceOf (PhpVar stepVar) leftClass)
        [ PhpAssign resVar (PhpVar stepVar), PhpGoto doneLabel ]
        []
    , PhpAssign accVar (PhpPropertyAccess (PhpVar stepVar) "value0")
    ]
  FoldMMaybe ->
    [ PhpIf (PhpInstanceOf (PhpVar stepVar) nothingClass)
        [ PhpAssign resVar nothingInstance, PhpGoto doneLabel ]
        []
    , PhpAssign accVar (PhpPropertyAccess (PhpVar stepVar) "value0")
    ]
  FoldMIdentity ->
    [ PhpAssign accVar (PhpVar stepVar) ]
