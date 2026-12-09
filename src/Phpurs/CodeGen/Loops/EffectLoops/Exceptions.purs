-- | Direct PHP `try`/`catch` lowering for `Effect.Exception.try` and
-- | `Effect.Exception.catchException` inside effect blocks.
module Phpurs.CodeGen.Loops.EffectLoops.Exceptions
  ( translateCatchEffect
  , translateTryEffect
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Effects (executeIfOpaque, isAllEffectBranch, isEffectNode)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common (OneArgAbs, leftClass, matchOneArgAbs, peelTco, rightClass)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translateTryEffect
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateTryEffect translate ctx nextId action =
  let
    resVar = "__try_res_" <> show nextId
    errVar = "__try_err_" <> show nextId
    effCtx = ctx { inEffectBlock = true, isTail = false, loops = [] }
    catchStmts = [ PhpAssign resVar (PhpNew leftClass [ PhpVar errVar ]) ]
    prep = prepareTryAction translate ctx effCtx resVar (nextId + 1) action
  in
    { stmts: prep.preStmts
        <> [ PhpAssign resVar PhpNull, PhpTryCatch prep.tryStmts errVar catchStmts ]
    , expr: PhpVar resVar
    , nextId: prep.nextId
    }

prepareTryAction
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> String
  -> Int
  -> TcoExpr
  -> { preStmts :: Array PhpExpr, tryStmts :: Array PhpExpr, nextId :: Int }
prepareTryAction translate ctx effCtx resVar nid action = case peelTco action of
  EffectDefer inner ->
    let
      resInner = translate effCtx nid inner
      valExpr = executeIfOpaque inner resInner.expr
    in
      { preStmts: []
      , tryStmts: resInner.stmts <> [ PhpAssign resVar (PhpNew rightClass [ valExpr ]) ]
      , nextId: resInner.nextId
      }
  _ | isEffectNode action || isAllEffectBranch action ->
    let
      resAct = translate effCtx nid action
    in
      { preStmts: []
      , tryStmts: resAct.stmts <> [ PhpAssign resVar (PhpNew rightClass [ resAct.expr ]) ]
      , nextId: resAct.nextId
      }
  _ ->
    let
      resAct = translateValue translate ctx nid action
      actVar = "__try_act_" <> show resAct.nextId
      execExpr = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
        [ PhpVar actVar ]
    in
      { preStmts: resAct.stmts <> [ PhpAssign actVar resAct.expr ]
      , tryStmts: [ PhpAssign resVar (PhpNew rightClass [ execExpr ]) ]
      , nextId: resAct.nextId + 1
      }

type CatchHandlerPrep =
  { preStmts :: Array PhpExpr
  , inline :: Maybe OneArgAbs
  , hVar :: Maybe String
  , nextId :: Int
  }

translateCatchEffect
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateCatchEffect translate ctx nextId handler action =
  let
    resVar = "__catch_res_" <> show nextId
    errVar = "__catch_err_" <> show nextId
    effCtx = ctx { inEffectBlock = true, isTail = false, loops = [] }
    handlerPrep = prepareCatchHandler translate ctx (nextId + 1) handler
    tryPrep = prepareCatchTry translate ctx effCtx resVar handlerPrep.nextId action
    catchRes = emitCatchBody translate ctx effCtx resVar errVar handlerPrep tryPrep.nextId
  in
    { stmts: handlerPrep.preStmts <> tryPrep.preStmts
        <> [ PhpAssign resVar PhpNull, PhpTryCatch tryPrep.tryStmts errVar catchRes.catchStmts ]
    , expr: PhpVar resVar
    , nextId: catchRes.nextId
    }

prepareCatchHandler :: Translate -> TranslationContext -> Int -> TcoExpr -> CatchHandlerPrep
prepareCatchHandler translate ctx nid handler = case matchOneArgAbs handler of
  Just abs1 -> { preStmts: [], inline: Just abs1, hVar: Nothing, nextId: nid }
  Nothing ->
    let
      resH = translateValue translate ctx nid handler
      hVar = "__catch_h_" <> show resH.nextId
    in
      { preStmts: resH.stmts <> [ PhpAssign hVar resH.expr ]
      , inline: Nothing
      , hVar: Just hVar
      , nextId: resH.nextId + 1
      }

prepareCatchTry
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> String
  -> Int
  -> TcoExpr
  -> { preStmts :: Array PhpExpr, tryStmts :: Array PhpExpr, nextId :: Int }
prepareCatchTry translate ctx effCtx resVar nid action = case peelTco action of
  EffectDefer inner ->
    let
      resInner = translate effCtx nid inner
      valExpr = executeIfOpaque inner resInner.expr
    in
      { preStmts: []
      , tryStmts: resInner.stmts <> [ PhpAssign resVar valExpr ]
      , nextId: resInner.nextId
      }
  _ | isEffectNode action || isAllEffectBranch action ->
    let
      resAct = translate effCtx nid action
    in
      { preStmts: []
      , tryStmts: resAct.stmts <> [ PhpAssign resVar resAct.expr ]
      , nextId: resAct.nextId
      }
  _ ->
    let
      resAct = translateValue translate ctx nid action
      actVar = "__catch_act_" <> show resAct.nextId
      execExpr = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
        [ PhpVar actVar ]
    in
      { preStmts: resAct.stmts <> [ PhpAssign actVar resAct.expr ]
      , tryStmts: [ PhpAssign resVar execExpr ]
      , nextId: resAct.nextId + 1
      }

emitCatchBody
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> String
  -> String
  -> CatchHandlerPrep
  -> Int
  -> { catchStmts :: Array PhpExpr, nextId :: Int }
emitCatchBody translate ctx effCtx resVar errVar handlerPrep nid = case handlerPrep.inline of
  Just { pId, pLvl, body: hBody } ->
    let
      oldName = localId pId pLvl
      catchCtx = effCtx
        { boundVars = Map.insert oldName errVar ctx.boundVars
        , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
        }
      hInner = case peelTco hBody of
        EffectDefer inner -> inner
        _ -> hBody
      resH = translate catchCtx nid hInner
      valExpr = executeIfOpaque hInner resH.expr
    in
      { catchStmts: resH.stmts <> [ PhpAssign resVar valExpr ], nextId: resH.nextId }
  Nothing -> case handlerPrep.hVar of
    Just hv ->
      let
        execCall = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
          [ PhpCall (PhpVar hv) [ PhpVar errVar ] ]
      in
        { catchStmts: [ PhpAssign resVar execCall ], nextId: nid }
    Nothing ->
      { catchStmts: [ PhpAssign resVar PhpNull ], nextId: nid }
