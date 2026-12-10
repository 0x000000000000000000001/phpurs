-- | Direct PHP `while` loop lowering for `Data.Foldable.foldM` and
-- | `Data.Traversable.traverseArrayImpl` over arrays in `Effect` and `ST`.
module Phpurs.CodeGen.Loops.EffectLoops.FoldM
  ( translateFoldMEffect
  , translateTraverseEffect
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..), snd)
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , TwoArgAbs
  , bindLoopVar
  , bindLoopVars
  , incStmt
  , matchOneArgAbs
  , matchTwoArgAbs
  , pushStmt
  )
import Phpurs.CodeGen.Loops.EffectLoops.Support (unwrapDefer)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

type FoldMVars =
  { baseId :: Int
  , accVar :: String
  , srcVar :: String
  , lenVar :: String
  , iVar :: String
  }

type TraverseVars =
  { baseId :: Int
  , srcVar :: String
  , lenVar :: String
  , outVar :: String
  , iVar :: String
  }

-- | Lower `Data.Foldable.foldM foldableArray (monadEffect | monadST) fn init xs`
-- | inside an Effect/ST block directly into a flat while loop with zero thunk/bind chain.
translateFoldMEffect
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
translateFoldMEffect translate ctx nextId fn initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    vars =
      { baseId
      , accVar: "__efm_acc_" <> show baseId
      , srcVar: "__efm_src_" <> show baseId
      , lenVar: "__efm_len_" <> show baseId
      , iVar: "__efm_i_" <> show baseId
      }
  in
    case matchTwoArgAbs fn of
      Just abs2 -> translateFoldMEffectInline translate ctx vars resInit resXs abs2
      Nothing -> translateFoldMEffectDynamic translate ctx vars resInit resXs fn

translateFoldMEffectInline
  :: Translate
  -> TranslationContext
  -> FoldMVars
  -> TranslationResult
  -> TranslationResult
  -> TwoArgAbs
  -> TranslationResult
translateFoldMEffectInline translate ctx vars resInit resXs abs2 =
  let
    innerBody = snd (unwrapDefer abs2.body)
    oldAcc = localId abs2.p1Id abs2.p1Lvl
    oldX = localId abs2.p2Id abs2.p2Lvl
    xVar = oldX <> "_" <> show (vars.baseId + 1)
    bodyCtx =
      (bindLoopVars [ Tuple oldAcc vars.accVar, Tuple oldX xVar ] (valueContext ctx))
        { inEffectBlock = true }
    resBody = translate bodyCtx (vars.baseId + 2) innerBody
    bodyExpr = executeIfOpaque innerBody resBody.expr
  in
    { stmts:
        resInit.stmts <> resXs.stmts <>
          [ PhpAssign vars.accVar resInit.expr
          , PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar)) ]
                  <> resBody.stmts
                  <> [ PhpAssign vars.accVar bodyExpr, incStmt vars.iVar ]
              )
          ]
    , expr: PhpVar vars.accVar
    , nextId: resBody.nextId
    }

translateFoldMEffectDynamic
  :: Translate
  -> TranslationContext
  -> FoldMVars
  -> TranslationResult
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
translateFoldMEffectDynamic translate ctx vars resInit resXs fn =
  let
    resFn = translateValue translate ctx (vars.baseId + 1) fn
    fnVar = "__efm_fn_" <> show resFn.nextId
  in
    { stmts:
        resInit.stmts <> resXs.stmts <> resFn.stmts <>
          [ PhpAssign fnVar resFn.expr
          , PhpAssign vars.accVar resInit.expr
          , PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              [ PhpAssign vars.accVar
                  ( PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
                      [ PhpCall (PhpVar fnVar)
                          [ PhpVar vars.accVar
                          , PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar)
                          ]
                      ]
                  )
              , incStmt vars.iVar
              ]
          ]
    , expr: PhpVar vars.accVar
    , nextId: resFn.nextId + 1
    }

-- | Lower `Data.Traversable.traverseArrayImpl` over `Effect` or `ST` inside an
-- | Effect/ST block into a flat while loop with zero closure/tree allocation.
translateTraverseEffect
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateTraverseEffect translate ctx nextId fn xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    vars =
      { baseId
      , srcVar: "__etr_src_" <> show baseId
      , lenVar: "__etr_len_" <> show baseId
      , outVar: "__etr_out_" <> show baseId
      , iVar: "__etr_i_" <> show baseId
      }
  in
    case matchOneArgAbs fn of
      Just abs1 -> translateTraverseEffectInline translate ctx vars resXs abs1
      Nothing -> translateTraverseEffectDynamic translate ctx vars resXs fn

translateTraverseEffectInline
  :: Translate
  -> TranslationContext
  -> TraverseVars
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
translateTraverseEffectInline translate ctx vars resXs abs1 =
  let
    innerBody = snd (unwrapDefer abs1.body)
    oldX = localId abs1.pId abs1.pLvl
    xVar = oldX <> "_" <> show (vars.baseId + 1)
    bodyCtx = (bindLoopVar oldX xVar (valueContext ctx)) { inEffectBlock = true }
    resBody = translate bodyCtx (vars.baseId + 2) innerBody
    bodyExpr = executeIfOpaque innerBody resBody.expr
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.outVar (PhpArray [])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar)) ]
                  <> resBody.stmts
                  <> [ pushStmt vars.outVar bodyExpr, incStmt vars.iVar ]
              )
          ]
    , expr: PhpVar vars.outVar
    , nextId: resBody.nextId
    }

translateTraverseEffectDynamic
  :: Translate
  -> TranslationContext
  -> TraverseVars
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
translateTraverseEffectDynamic translate ctx vars resXs fn =
  let
    resFn = translateValue translate ctx (vars.baseId + 1) fn
    fnVar = "__etr_fn_" <> show resFn.nextId
    callExpr = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
      [ PhpCall (PhpVar fnVar) [ PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar) ] ]
  in
    { stmts:
        resXs.stmts <> resFn.stmts <>
          [ PhpAssign fnVar resFn.expr
          , PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.outVar (PhpArray [])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              [ pushStmt vars.outVar callExpr, incStmt vars.iVar ]
          ]
    , expr: PhpVar vars.outVar
    , nextId: resFn.nextId + 1
    }
