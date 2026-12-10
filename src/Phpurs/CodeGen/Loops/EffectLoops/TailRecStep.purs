-- | Step-body lowering for inlined `Effect` and `ST` `tailRecM` loops.
module Phpurs.CodeGen.Loops.EffectLoops.TailRecStep
  ( translateTailRecStep
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( StepOut
  , bindLoopVar
  , doneClass
  , failMsgStmt
  , failedPatternMatchStmt
  , isCtor1
  , loopClass
  , peelTco
  , translateStepBranch
  , translateStepLet
  )
import Phpurs.CodeGen.Loops.EffectLoops.Support (discardEffectStmt)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

type EffectStepTarget =
  { paramVar :: String
  , loopLabel :: String
  , resVar :: String
  , doneLabel :: String
  }

-- | Lower an inlined `Effect`/`ST` `tailRecM` step body into flat `goto`
-- | statements, deforesting saturated `Loop` and `Done` leaves.
translateTailRecStep
  :: Translate -> TranslationContext -> EffectStepTarget -> Int -> TcoExpr -> StepOut
translateTailRecStep translate ctx target nextId expr = case peelTco expr of
  EffectDefer inner -> translateTailRecStep translate ctx target nextId inner
  EffectPure val -> emitTailRecStepValue translate ctx target nextId val
  EffectBind ident lvl val body ->
    translateTailRecBind translate ctx target nextId ident lvl val body
  Let ident lvl val body ->
    translateStepLet translate ctx nextId ident lvl val body recurse
  Branch pairs def ->
    translateStepBranch translate ctx [] nextId pairs def recurse
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  _ ->
    let
      res = translate ((valueContext ctx) { inEffectBlock = true }) nextId expr
      stepExpr = executeIfOpaque expr res.expr
    in
      emitTailRecDynamicDispatch target res.stmts stepExpr res.nextId
  where
  recurse c nid e = translateTailRecStep translate c target nid e

translateTailRecBind
  :: Translate
  -> TranslationContext
  -> EffectStepTarget
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> StepOut
translateTailRecBind translate ctx target nextId ident lvl val body =
  let
    resVal = translate ((valueContext ctx) { inEffectBlock = true }) nextId val
    valExpr = executeIfOpaque val resVal.expr
  in
    if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
      let
        execStmt = discardEffectStmt val resVal.expr
        resBody = translateTailRecStep translate ctx target resVal.nextId body
      in
        { stmts: resVal.stmts <> execStmt <> resBody.stmts, nextId: resBody.nextId }
    else
      let
        oldName = localId ident lvl
        varName = oldName <> "_" <> show resVal.nextId
        newCtx = bindLoopVar oldName varName ctx
        resBody = translateTailRecStep translate newCtx target (resVal.nextId + 1) body
      in
        { stmts: resVal.stmts <> [ PhpAssign varName valExpr ] <> resBody.stmts
        , nextId: resBody.nextId
        }

emitTailRecStepValue
  :: Translate -> TranslationContext -> EffectStepTarget -> Int -> TcoExpr -> StepOut
emitTailRecStepValue translate ctx target nextId val
  | Just nextArg <- isCtor1 "Control.Monad.Rec.Class" "Loop" val =
      let
        res = translateValue translate ctx nextId nextArg
      in
        { stmts: res.stmts <> [ PhpAssign target.paramVar res.expr, PhpGoto target.loopLabel ]
        , nextId: res.nextId
        }
  | Just doneVal <- isCtor1 "Control.Monad.Rec.Class" "Done" val =
      let
        res = translateValue translate ctx nextId doneVal
      in
        { stmts: res.stmts <> [ PhpAssign target.resVar res.expr, PhpGoto target.doneLabel ]
        , nextId: res.nextId
        }
  | otherwise =
      let
        res = translateValue translate ctx nextId val
      in
        emitTailRecDynamicDispatch target res.stmts res.expr res.nextId

emitTailRecDynamicDispatch :: EffectStepTarget -> Array PhpExpr -> PhpExpr -> Int -> StepOut
emitTailRecDynamicDispatch target preStmts stepExpr nid =
  let
    tmp = "__trec_dyn_" <> show nid
  in
    { stmts:
        preStmts <>
          [ PhpAssign tmp stepExpr
          , PhpIf (PhpInstanceOf (PhpVar tmp) loopClass)
              [ PhpAssign target.paramVar (PhpPropertyAccess (PhpVar tmp) "value0")
              , PhpGoto target.loopLabel
              ]
              []
          , PhpIf (PhpInstanceOf (PhpVar tmp) doneClass)
              [ PhpAssign target.resVar (PhpPropertyAccess (PhpVar tmp) "value0")
              , PhpGoto target.doneLabel
              ]
              []
          , failedPatternMatchStmt
          ]
    , nextId: nid + 1
    }
