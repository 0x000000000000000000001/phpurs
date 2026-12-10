-- | Direct PHP `try`/`catch` lowering for `Effect.Exception.try` and
-- | `Effect.Exception.catchException` inside effect blocks.
module Phpurs.CodeGen.Loops.EffectLoops.Exceptions
  ( translateCatchEffect
  , translateTryEffect
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..), snd)
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Effects (executeIfOpaque, isAllEffectBranch, isEffectNode)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , bindLoopVar
  , leftClass
  , matchOneArgAbs
  , rightClass
  )
import Phpurs.CodeGen.Loops.EffectLoops.Support (unwrapDefer)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

data CatchHandler
  = InlineHandler OneArgAbs
  | DynamicHandler String

type CatchHandlerPrep =
  { preStmts :: Array PhpExpr
  , handler :: CatchHandler
  , nextId :: Int
  }

-- | Lower `Effect.Exception.try action` directly into PHP `try`/`catch`,
-- | wrapping normal results in `Right` and caught exceptions in `Left`.
translateTryEffect
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateTryEffect translate ctx nextId action =
  let
    resVar = "__try_res_" <> show nextId
    errVar = "__try_err_" <> show nextId
    effCtx = ctx { inEffectBlock = true, isTail = false, loops = [] }
    catchStmts = [ PhpAssign resVar (PhpNew leftClass [ PhpVar errVar ]) ]
    prep = prepareAction translate ctx effCtx "__try_act_" resVar
      (\v -> PhpNew rightClass [ v ])
      (nextId + 1)
      action
  in
    { stmts: prep.preStmts
        <> [ PhpAssign resVar PhpNull, PhpTryCatch prep.tryStmts errVar catchStmts ]
    , expr: PhpVar resVar
    , nextId: prep.nextId
    }

-- | Lower `Effect.Exception.catchException handler action` directly into PHP
-- | `try`/`catch`, inlining `handler` when it is a literal 1-arg abstraction.
translateCatchEffect
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateCatchEffect translate ctx nextId handler action =
  let
    resVar = "__catch_res_" <> show nextId
    errVar = "__catch_err_" <> show nextId
    effCtx = ctx { inEffectBlock = true, isTail = false, loops = [] }
    handlerPrep = prepareCatchHandler translate ctx (nextId + 1) handler
    tryPrep = prepareAction translate ctx effCtx "__catch_act_" resVar identity handlerPrep.nextId
      action
    catchRes = emitCatchBody translate effCtx resVar errVar handlerPrep.handler tryPrep.nextId
  in
    { stmts: handlerPrep.preStmts <> tryPrep.preStmts
        <> [ PhpAssign resVar PhpNull, PhpTryCatch tryPrep.tryStmts errVar catchRes.catchStmts ]
    , expr: PhpVar resVar
    , nextId: catchRes.nextId
    }

prepareAction
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> String
  -> String
  -> (PhpExpr -> PhpExpr)
  -> Int
  -> TcoExpr
  -> { preStmts :: Array PhpExpr, tryStmts :: Array PhpExpr, nextId :: Int }
prepareAction translate ctx effCtx actPrefix resVar wrapVal nid action =
  case unwrapDefer action of
    Tuple true inner ->
      let
        resInner = translate effCtx nid inner
        valExpr = executeIfOpaque inner resInner.expr
      in
        { preStmts: []
        , tryStmts: resInner.stmts <> [ PhpAssign resVar (wrapVal valExpr) ]
        , nextId: resInner.nextId
        }
    Tuple false _ | isEffectNode action || isAllEffectBranch action ->
      let
        resAct = translate effCtx nid action
      in
        { preStmts: []
        , tryStmts: resAct.stmts <> [ PhpAssign resVar (wrapVal resAct.expr) ]
        , nextId: resAct.nextId
        }
    Tuple false _ ->
      let
        resAct = translateValue translate ctx nid action
        actVar = actPrefix <> show resAct.nextId
        execExpr = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
          [ PhpVar actVar ]
      in
        { preStmts: resAct.stmts <> [ PhpAssign actVar resAct.expr ]
        , tryStmts: [ PhpAssign resVar (wrapVal execExpr) ]
        , nextId: resAct.nextId + 1
        }

prepareCatchHandler :: Translate -> TranslationContext -> Int -> TcoExpr -> CatchHandlerPrep
prepareCatchHandler translate ctx nid handler = case matchOneArgAbs handler of
  Just abs1 -> { preStmts: [], handler: InlineHandler abs1, nextId: nid }
  Nothing ->
    let
      resH = translateValue translate ctx nid handler
      hVar = "__catch_h_" <> show resH.nextId
    in
      { preStmts: resH.stmts <> [ PhpAssign hVar resH.expr ]
      , handler: DynamicHandler hVar
      , nextId: resH.nextId + 1
      }

emitCatchBody
  :: Translate
  -> TranslationContext
  -> String
  -> String
  -> CatchHandler
  -> Int
  -> { catchStmts :: Array PhpExpr, nextId :: Int }
emitCatchBody translate effCtx resVar errVar handler nid = case handler of
  InlineHandler { pId, pLvl, body: hBody } ->
    let
      oldName = localId pId pLvl
      catchCtx = bindLoopVar oldName errVar effCtx
      hInner = snd (unwrapDefer hBody)
      resH = translate catchCtx nid hInner
      valExpr = executeIfOpaque hInner resH.expr
    in
      { catchStmts: resH.stmts <> [ PhpAssign resVar valExpr ], nextId: resH.nextId }
  DynamicHandler hv ->
    let
      execCall = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
        [ PhpCall (PhpVar hv) [ PhpVar errVar ] ]
    in
      { catchStmts: [ PhpAssign resVar execCall ], nextId: nid }
