-- | Allocation-free PHP `goto`/`while` lowering for `Effect` and `ST`
-- | `tailRecM` loops (direct calls and recognized inlined `Ref` loops).
module Phpurs.CodeGen.Loops.EffectLoops.TailRec
  ( translateDirectTailRec
  , tryTranslateTailRecBind
  , tryTranslateTailRecLet
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , doneClass
  , failedPatternMatchStmt
  , loopClass
  , matchOneArgAbs
  )
import Phpurs.CodeGen.Loops.EffectLoops.TailRecMatch
  ( DoneCont(..)
  , InlinedTailRecMatch
  , matchInlinedTailRecCore
  , matchTailRecCore
  )
import Phpurs.CodeGen.Loops.EffectLoops.TailRecStep (translateTailRecStep)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (Level)

translateDirectTailRec
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateDirectTailRec translate ctx nextId stepFn initArg =
  case matchOneArgAbs stepFn of
    Just abs1 ->
      let
        res = lowerInlineTailRecBlock translate ctx nextId abs1 initArg
      in
        { stmts: res.stmts, expr: PhpVar res.resVar, nextId: res.nextId }
    Nothing ->
      let
        res = lowerDynamicTailRecBlock translate ctx nextId stepFn initArg
      in
        { stmts: res.stmts, expr: PhpVar res.resVar, nextId: res.nextId }

-- | Lower `Let step (\param -> stepBody) <tailRecM core>` directly into an
-- | allocation-free PHP `goto` loop with inlined `stepBody`.
tryTranslateTailRecLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryTranslateTailRecLet translate ctx nextId stepId stepLvl stepVal core
  | not ctx.inEffectBlock = Nothing
  | otherwise = do
      abs1 <- matchOneArgAbs stepVal
      if totalUsagesOf (TcoLocal stepId stepLvl) (tcoAnalysisOf core) /= 2 then Nothing
      else do
        matched <- matchTailRecCore (Just stepLvl) core
        let res = lowerInlineTailRecBlock translate ctx nextId abs1 matched.initArg
        pure (finishDoneCont translate ctx res.nextId res.resVar res.stmts matched.doneCont)

-- | Lower an inlined or polymorphic `tailRecM` core (`Effect` or `ST`) into a
-- | direct `while ($step instanceof Loop)` loop with zero `Ref` allocation.
tryTranslateTailRecBind
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Maybe TranslationResult
tryTranslateTailRecBind translate ctx nextId expr
  | not ctx.inEffectBlock = Nothing
  | otherwise = case matchTailRecCore Nothing expr of
      Just matched ->
        let
          res = lowerDynamicTailRecBlock translate ctx nextId matched.stepFn matched.initArg
        in
          Just (finishDoneCont translate ctx res.nextId res.resVar res.stmts matched.doneCont)
      Nothing -> case matchInlinedTailRecCore expr of
        Just inl ->
          let
            res = lowerInlinedStepTailRecBlock translate ctx nextId inl
          in
            Just (finishDoneCont translate ctx res.nextId res.resVar res.stmts inl.doneCont)
        Nothing -> Nothing

lowerInlinedStepTailRecBlock
  :: Translate
  -> TranslationContext
  -> Int
  -> InlinedTailRecMatch
  -> { stmts :: Array PhpExpr, resVar :: String, nextId :: Int }
lowerInlinedStepTailRecBlock translate ctx nextId inl =
  let
    loopLabel = "tco_eff_loop_" <> show nextId
    doneLabel = "tco_eff_done_" <> show nextId
    resVar = "__trec_res_" <> show nextId
    paramVar = case inl.param of
      Just p -> localId p.id p.lvl <> "_" <> show (nextId + 1)
      Nothing -> "__trec_arg_" <> show (nextId + 1)
    target = { paramVar, loopLabel, resVar, doneLabel }
    initCtx = (valueContext ctx) { inEffectBlock = true }
    resInit = translateTailRecStep translate initCtx target (nextId + 2) inl.initStep
    loopBound = case inl.param of
      Just p -> Map.insert (localId p.id p.lvl) paramVar ctx.boundVars
      Nothing -> ctx.boundVars
    loopCtx = (valueContext ctx) { boundVars = loopBound, inEffectBlock = true }
    resLoop = translateTailRecStep translate loopCtx target resInit.nextId inl.loopStep
  in
    { stmts:
        [ PhpAssign paramVar PhpNull, PhpAssign resVar PhpNull ]
          <> resInit.stmts
          <> [ PhpLabel loopLabel ]
          <> resLoop.stmts
          <> [ PhpLabel doneLabel ]
    , resVar
    , nextId: resLoop.nextId
    }

lowerInlineTailRecBlock
  :: Translate
  -> TranslationContext
  -> Int
  -> OneArgAbs
  -> TcoExpr
  -> { stmts :: Array PhpExpr, resVar :: String, nextId :: Int }
lowerInlineTailRecBlock translate ctx nextId abs1 initArg =
  let
    loopLabel = "tco_eff_loop_" <> show nextId
    doneLabel = "tco_eff_done_" <> show nextId
    resVar = "__trec_res_" <> show nextId
    resInit = translateValue translate ctx (nextId + 1) initArg
    oldParam = localId abs1.pId abs1.pLvl
    paramVar = oldParam <> "_" <> show resInit.nextId
    stepCtx = (valueContext ctx)
      { boundVars = Map.insert oldParam paramVar ctx.boundVars
      , inEffectBlock = true
      }
    target = { paramVar, loopLabel, resVar, doneLabel }
    resStep = translateTailRecStep translate stepCtx target (resInit.nextId + 1) abs1.body
  in
    { stmts:
        resInit.stmts
          <>
            [ PhpAssign paramVar resInit.expr
            , PhpAssign resVar PhpNull
            , PhpLabel loopLabel
            ]
          <> resStep.stmts
          <> [ PhpLabel doneLabel ]
    , resVar
    , nextId: resStep.nextId
    }

lowerDynamicTailRecBlock
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> { stmts :: Array PhpExpr, resVar :: String, nextId :: Int }
lowerDynamicTailRecBlock translate ctx nextId stepFn initArg =
  let
    resFn = translateValue translate ctx nextId stepFn
    resInit = translateValue translate ctx resFn.nextId initArg
    baseId = resInit.nextId
    stepVar = "__trec_step_" <> show baseId
    resVar = "__trec_res_" <> show baseId
    fnNeedBind = case resFn.expr of
      PhpVar _ -> false
      PhpGlobalVar _ _ -> false
      _ -> true
    fnVarName = "__trec_fn_" <> show baseId
    fnBindStmts = if fnNeedBind then [ PhpAssign fnVarName resFn.expr ] else []
    fnExpr = if fnNeedBind then PhpVar fnVarName else resFn.expr
    runStep argExpr =
      PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
        [ PhpCall fnExpr [ argExpr ] ]
  in
    { stmts:
        resFn.stmts <> fnBindStmts <> resInit.stmts <>
          [ PhpAssign stepVar (runStep resInit.expr)
          , PhpWhile (PhpInstanceOf (PhpVar stepVar) loopClass)
              [ PhpAssign stepVar (runStep (PhpPropertyAccess (PhpVar stepVar) "value0")) ]
          , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar stepVar) doneClass))
              [ failedPatternMatchStmt ]
              []
          , PhpAssign resVar (PhpPropertyAccess (PhpVar stepVar) "value0")
          ]
    , resVar
    , nextId: baseId + 1
    }

finishDoneCont
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> Array PhpExpr
  -> DoneCont
  -> TranslationResult
finishDoneCont translate ctx nextId resVar loopBlock = case _ of
  DoneEnd ->
    { stmts: loopBlock, expr: PhpVar resVar, nextId }
  DoneLet bindId bindLvl rest ->
    let
      oldName = localId bindId bindLvl
      newBound = Map.insert oldName resVar ctx.boundVars
      resRest = translate (ctx { boundVars = newBound, inEffectBlock = true }) nextId rest
    in
      { stmts: loopBlock <> resRest.stmts
      , expr: executeIfOpaque rest resRest.expr
      , nextId: resRest.nextId
      }
  DoneRaw finalId finalLvl cont ->
    let
      oldName = localId finalId finalLvl
      finalVar = oldName <> "_" <> show nextId
      newBound = Map.insert oldName finalVar ctx.boundVars
      resCont = translate (ctx { boundVars = newBound, inEffectBlock = true }) (nextId + 1) cont
    in
      { stmts: loopBlock <> [ PhpAssign finalVar (PhpNew doneClass [ PhpVar resVar ]) ] <>
          resCont.stmts
      , expr: executeIfOpaque cont resCont.expr
      , nextId: resCont.nextId
      }
