-- | Direct PHP `while` loop lowering for imperative `Effect`/`ST` loop
-- | primitives (`forE`/`ST.for`, `foreachE`/`ST.foreach`, `whileE`/`ST.while`,
-- | `untilE`).
module Phpurs.CodeGen.Loops.EffectLoops.Iterators
  ( translateForLoop
  , translateForeachLoop
  , translateUntilLoop
  , translateWhileLoop
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..), snd)
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque, isEffectNode)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common (OneArgAbs, bindLoopVar, incStmt, matchOneArgAbs)
import Phpurs.CodeGen.Loops.EffectLoops.Support (discardEffectStmt, unwrapDefer)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

-- | Lower `Effect.forE` / `ST.for` into a native PHP `while` loop.
translateForLoop
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
translateForLoop translate ctx nextId lo hi fn =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
    hiVar = "__eff_hi_" <> show resHi.nextId
    idAfterHi = resHi.nextId + 1
  in
    case matchOneArgAbs fn of
      Just abs1 -> translateForInline translate ctx idAfterHi hiVar resLo resHi abs1
      Nothing -> translateForDynamic translate ctx idAfterHi hiVar resLo resHi fn

translateForInline
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> TranslationResult
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
translateForInline translate ctx idAfterHi hiVar resLo resHi abs1 =
  let
    oldName = localId abs1.pId abs1.pLvl
    idxVar = oldName <> "_" <> show idAfterHi
    innerBody = snd (unwrapDefer abs1.body)
    bodyCtx = (bindLoopVar oldName idxVar (valueContext ctx)) { inEffectBlock = true }
    resBody = translate bodyCtx (idAfterHi + 1) innerBody
    execStmt = discardEffectStmt innerBody resBody.expr
    loopStmts = resBody.stmts <> execStmt <> [ incStmt idxVar ]
  in
    { stmts:
        resLo.stmts <> resHi.stmts <>
          [ PhpAssign hiVar resHi.expr
          , PhpAssign idxVar resLo.expr
          , PhpWhile (PhpBinOp "<" (PhpVar idxVar) (PhpVar hiVar)) loopStmts
          ]
    , expr: PhpNull
    , nextId: resBody.nextId
    }

translateForDynamic
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> TranslationResult
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
translateForDynamic translate ctx idAfterHi hiVar resLo resHi fn =
  let
    resFn = translateValue translate ctx idAfterHi fn
    fnVar = "__eff_fn_" <> show resFn.nextId
    idxVar = "__eff_i_" <> show resFn.nextId
    callStmt = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
      [ PhpCall (PhpVar fnVar) [ PhpVar idxVar ] ]
  in
    { stmts:
        resLo.stmts <> resHi.stmts <> resFn.stmts <>
          [ PhpAssign hiVar resHi.expr
          , PhpAssign fnVar resFn.expr
          , PhpAssign idxVar resLo.expr
          , PhpWhile (PhpBinOp "<" (PhpVar idxVar) (PhpVar hiVar)) [ callStmt, incStmt idxVar ]
          ]
    , expr: PhpNull
    , nextId: resFn.nextId + 1
    }

-- | Lower `Effect.foreachE` / `ST.foreach` into an indexed PHP `while` loop.
translateForeachLoop
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateForeachLoop translate ctx nextId xs fn =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    vars =
      { xsVar: "__eff_xs_" <> show baseId
      , lenVar: "__eff_len_" <> show baseId
      , idxVar: "__eff_i_" <> show baseId
      }
    idAfter = baseId + 1
  in
    case matchOneArgAbs fn of
      Just abs1 -> translateForeachInline translate ctx idAfter vars resXs abs1
      Nothing -> translateForeachDynamic translate ctx idAfter vars resXs fn

translateForeachInline
  :: Translate
  -> TranslationContext
  -> Int
  -> { xsVar :: String, lenVar :: String, idxVar :: String }
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
translateForeachInline translate ctx idAfter { xsVar, lenVar, idxVar } resXs abs1 =
  let
    oldName = localId abs1.pId abs1.pLvl
    elemVar = oldName <> "_" <> show idAfter
    innerBody = snd (unwrapDefer abs1.body)
    bodyCtx = (bindLoopVar oldName elemVar (valueContext ctx)) { inEffectBlock = true }
    resBody = translate bodyCtx (idAfter + 1) innerBody
    execStmt = discardEffectStmt innerBody resBody.expr
    loopStmts =
      [ PhpAssign elemVar (PhpArrayIndex (PhpVar xsVar) (PhpVar idxVar)) ]
        <> resBody.stmts
        <> execStmt
        <> [ incStmt idxVar ]
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign xsVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar xsVar ])
          , PhpAssign idxVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar idxVar) (PhpVar lenVar)) loopStmts
          ]
    , expr: PhpNull
    , nextId: resBody.nextId
    }

translateForeachDynamic
  :: Translate
  -> TranslationContext
  -> Int
  -> { xsVar :: String, lenVar :: String, idxVar :: String }
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
translateForeachDynamic translate ctx idAfter { xsVar, lenVar, idxVar } resXs fn =
  let
    resFn = translateValue translate ctx idAfter fn
    fnVar = "__eff_fn_" <> show resFn.nextId
    callStmt = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
      [ PhpCall (PhpVar fnVar) [ PhpArrayIndex (PhpVar xsVar) (PhpVar idxVar) ] ]
  in
    { stmts:
        resXs.stmts <> resFn.stmts <>
          [ PhpAssign xsVar resXs.expr
          , PhpAssign fnVar resFn.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar xsVar ])
          , PhpAssign idxVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar idxVar) (PhpVar lenVar)) [ callStmt, incStmt idxVar ]
          ]
    , expr: PhpNull
    , nextId: resFn.nextId + 1
    }

-- | Lower `Effect.whileE` / `ST.while` into a guarded PHP `while` loop.
translateWhileLoop
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateWhileLoop translate ctx nextId cond body =
  let
    Tuple condDefer condInner = unwrapDefer cond
    Tuple bodyDefer bodyInner = unwrapDefer body
    condInline = condDefer || isEffectNode condInner
    bodyInline = bodyDefer || isEffectNode bodyInner
    flagVar = "__eff_cond_" <> show nextId
    condPrep = prepareWhilePart translate ctx "__eff_cfn_" condInline (nextId + 1) cond
    bodyPrep = prepareWhilePart translate ctx "__eff_bfn_" bodyInline condPrep.nextId body
    resCond = evalWhileCond translate ctx condInner condPrep.fnVar bodyPrep.nextId
    resBody = evalWhileBody translate ctx bodyInner bodyPrep.fnVar resCond.nextId
  in
    { stmts:
        condPrep.preStmts <> bodyPrep.preStmts <>
          [ PhpAssign flagVar (PhpBoolean true)
          , PhpWhile (PhpVar flagVar)
              ( resCond.stmts <>
                  [ PhpAssign flagVar resCond.expr
                  , PhpIf (PhpVar flagVar) resBody.stmts []
                  ]
              )
          ]
    , expr: PhpNull
    , nextId: resBody.nextId
    }

prepareWhilePart
  :: Translate
  -> TranslationContext
  -> String
  -> Boolean
  -> Int
  -> TcoExpr
  -> { preStmts :: Array PhpExpr, fnVar :: Maybe String, nextId :: Int }
prepareWhilePart translate ctx prefix isInline nid expr =
  if isInline then
    { preStmts: [], fnVar: Nothing, nextId: nid }
  else
    let
      r = translateValue translate ctx nid expr
      v = prefix <> show r.nextId
    in
      { preStmts: r.stmts <> [ PhpAssign v r.expr ], fnVar: Just v, nextId: r.nextId + 1 }

evalWhileCond
  :: Translate
  -> TranslationContext
  -> TcoExpr
  -> Maybe String
  -> Int
  -> { stmts :: Array PhpExpr, expr :: PhpExpr, nextId :: Int }
evalWhileCond translate ctx condInner mbFnVar nid = case mbFnVar of
  Nothing ->
    let
      r = translate ((valueContext ctx) { inEffectBlock = true }) nid condInner
    in
      { stmts: r.stmts, expr: executeIfOpaque condInner r.expr, nextId: r.nextId }
  Just cVar ->
    { stmts: []
    , expr: PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect) [ PhpVar cVar ]
    , nextId: nid
    }

evalWhileBody
  :: Translate
  -> TranslationContext
  -> TcoExpr
  -> Maybe String
  -> Int
  -> { stmts :: Array PhpExpr, nextId :: Int }
evalWhileBody translate ctx bodyInner mbFnVar nid = case mbFnVar of
  Nothing ->
    let
      r = translate ((valueContext ctx) { inEffectBlock = true }) nid bodyInner
    in
      { stmts: r.stmts <> discardEffectStmt bodyInner r.expr, nextId: r.nextId }
  Just bVar ->
    { stmts: [ PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect) [ PhpVar bVar ] ]
    , nextId: nid
    }

-- | Lower `Effect.untilE` into a `while (!$done)` loop.
translateUntilLoop :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateUntilLoop translate ctx nextId body =
  let
    Tuple bodyDefer bodyInner = unwrapDefer body
    bodyInline = bodyDefer || isEffectNode bodyInner
    doneVar = "__eff_done_" <> show nextId
  in
    if bodyInline then
      let
        resBody = translate ((valueContext ctx) { inEffectBlock = true }) (nextId + 1) bodyInner
      in
        { stmts:
            [ PhpAssign doneVar (PhpBoolean false)
            , PhpWhile (PhpUnaryOp "!" (PhpVar doneVar))
                (resBody.stmts <> [ PhpAssign doneVar (executeIfOpaque bodyInner resBody.expr) ])
            ]
        , expr: PhpNull
        , nextId: resBody.nextId
        }
    else
      let
        resFn = translateValue translate ctx (nextId + 1) body
        fnVar = "__eff_ufn_" <> show resFn.nextId
      in
        { stmts:
            resFn.stmts <>
              [ PhpAssign fnVar resFn.expr
              , PhpAssign doneVar (PhpBoolean false)
              , PhpWhile (PhpUnaryOp "!" (PhpVar doneVar))
                  [ PhpAssign doneVar
                      ( PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
                          [ PhpVar fnVar ]
                      )
                  ]
              ]
        , expr: PhpNull
        , nextId: resFn.nextId + 1
        }
