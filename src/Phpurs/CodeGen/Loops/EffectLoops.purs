-- | Direct PHP loop lowering for `Effect`/`ST` loop primitives (`forE`, `foreachE`,
-- | `whileE`, `untilE`, `ST.for`, `ST.foreach`, `ST.while`, `ST.run`,
-- | `unsafePerformEffect`) and `tailRecM` loops in `Effect`/`ST`.
module Phpurs.CodeGen.Loops.EffectLoops
  ( discardEffectStmt
  , translateEffectLoopCall
  , tryTranslateTailRecBind
  , tryTranslateTailRecLet
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque, isAllEffectBranch, isEffectNode)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , totalUsagesOf
  , translateValue
  )
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendEffect(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

loopClass :: String
loopClass = "\\Control\\Monad\\Rec\\Class\\Control_Monad_Rec_Class_Loop"

doneClass :: String
doneClass = "\\Control\\Monad\\Rec\\Class\\Control_Monad_Rec_Class_Done"

-- | Lower saturated Effect/ST loop calls (when `ctx.inEffectBlock`) and
-- | `ST.Internal.run` / `Effect.Unsafe.unsafePerformEffect` (in any context).
translateEffectLoopCall
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
translateEffectLoopCall translate ctx nextId expr =
  let
    Tuple head args = flattenAnyCall expr
  in
    case peelTco head of
      Var (Qualified (Just (ModuleName modName)) (Ident name)) ->
        case modName, name, args of
          "Control.Monad.ST.Internal", "run", [ eff ] ->
            Just (translateRunEffect translate ctx nextId eff)
          "Effect.Unsafe", "unsafePerformEffect", [ eff ] ->
            Just (translateRunEffect translate ctx nextId eff)
          "Effect", "forE", [ lo, hi, fn ] | ctx.inEffectBlock ->
            Just (translateForLoop translate ctx nextId lo hi fn)
          "Control.Monad.ST.Internal", "for", [ lo, hi, fn ] | ctx.inEffectBlock ->
            Just (translateForLoop translate ctx nextId lo hi fn)
          "Effect", "foreachE", [ xs, fn ] | ctx.inEffectBlock ->
            Just (translateForeachLoop translate ctx nextId xs fn)
          "Control.Monad.ST.Internal", "foreach", [ xs, fn ] | ctx.inEffectBlock ->
            Just (translateForeachLoop translate ctx nextId xs fn)
          "Effect", "whileE", [ cond, body ] | ctx.inEffectBlock ->
            Just (translateWhileLoop translate ctx nextId cond body)
          "Control.Monad.ST.Internal", "while", [ cond, body ] | ctx.inEffectBlock ->
            Just (translateWhileLoop translate ctx nextId cond body)
          "Effect", "untilE", [ body ] | ctx.inEffectBlock ->
            Just (translateUntilLoop translate ctx nextId body)
          "Effect.Exception", "try", [ action ] | ctx.inEffectBlock ->
            Just (translateTryEffect translate ctx nextId action)
          "Effect.Exception", "catchException", [ handler, action ] | ctx.inEffectBlock ->
            Just (translateCatchEffect translate ctx nextId handler action)
          "Control.Monad.Rec.Class", "tailRecM", [ dict, stepFn, initArg ]
            | ctx.inEffectBlock && isEffectOrStMonadRec dict ->
                Just (translateDirectTailRec translate ctx nextId stepFn initArg)
          "Foreign.Object.ST", "poke", [ k, v, obj ] | ctx.inEffectBlock ->
            Just (translateForeignObjectPoke translate ctx nextId k v obj)
          "Data.Foldable", "foldM", [ foldDict, monadDict, fn, initArg, xs ]
            | ctx.inEffectBlock && isFoldableArray foldDict && isEffectOrStMonad monadDict ->
                Just (translateFoldMEffect translate ctx nextId fn initArg xs)
          _, _, _ -> Nothing
      Accessor dict (GetProp "tailRecM")
        | ctx.inEffectBlock && isEffectOrStMonadRec dict -> case args of
            [ stepFn, initArg ] ->
              Just (translateDirectTailRec translate ctx nextId stepFn initArg)
            _ -> Nothing
      _ -> Nothing
  where
  isEffectOrStMonadRec d = case peelTco d of
    Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "monadRecEffect")) -> true
    Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadRecST")) -> true
    _ -> false

  isFoldableArray d = case peelTco d of
    Var (Qualified (Just (ModuleName "Data.Foldable")) (Ident "foldableArray")) -> true
    _ -> false

  isEffectOrStMonad d = case peelTco d of
    Var (Qualified (Just (ModuleName "Effect")) (Ident "monadEffect")) -> true
    Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadST")) -> true
    _ -> false

translateTryEffect
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateTryEffect translate ctx nextId action =
  let
    resVar = "__try_res_" <> show nextId
    errVar = "__try_err_" <> show nextId
    effCtx = ctx { inEffectBlock = true, isTail = false, loops = [] }
    catchStmts =
      [ PhpAssign resVar (PhpNew "\\Data\\Either\\Data_Either_Left" [ PhpVar errVar ]) ]
  in
    case peelTco action of
      EffectDefer inner ->
        let
          resInner = translate effCtx (nextId + 1) inner
          valExpr = executeIfOpaque inner resInner.expr
          tryStmts = resInner.stmts
            <> [ PhpAssign resVar (PhpNew "\\Data\\Either\\Data_Either_Right" [ valExpr ]) ]
        in
          { stmts: [ PhpAssign resVar PhpNull, PhpTryCatch tryStmts errVar catchStmts ]
          , expr: PhpVar resVar
          , nextId: resInner.nextId
          }
      _ | isEffectNode action || isAllEffectBranch action ->
        let
          resAct = translate effCtx (nextId + 1) action
          tryStmts = resAct.stmts
            <> [ PhpAssign resVar (PhpNew "\\Data\\Either\\Data_Either_Right" [ resAct.expr ]) ]
        in
          { stmts: [ PhpAssign resVar PhpNull, PhpTryCatch tryStmts errVar catchStmts ]
          , expr: PhpVar resVar
          , nextId: resAct.nextId
          }
      _ ->
        let
          resAct = translateValue translate ctx (nextId + 1) action
          actVar = "__try_act_" <> show resAct.nextId
          execExpr = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
            [ PhpVar actVar ]
          tryStmts =
            [ PhpAssign resVar (PhpNew "\\Data\\Either\\Data_Either_Right" [ execExpr ]) ]
        in
          { stmts: resAct.stmts
              <>
                [ PhpAssign actVar resAct.expr
                , PhpAssign resVar PhpNull
                , PhpTryCatch tryStmts errVar catchStmts
                ]
          , expr: PhpVar resVar
          , nextId: resAct.nextId + 1
          }

translateCatchEffect
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateCatchEffect translate ctx nextId handler action =
  let
    resVar = "__catch_res_" <> show nextId
    errVar = "__catch_err_" <> show nextId
    effCtx = ctx { inEffectBlock = true, isTail = false, loops = [] }
    handlerPrep = case matchSingleArgAbs handler of
      Just abs1 -> { preStmts: [], inline: Just abs1, hVar: Nothing, nextId: nextId + 1 }
      Nothing ->
        let
          resH = translateValue translate ctx (nextId + 1) handler
          hVar = "__catch_h_" <> show resH.nextId
        in
          { preStmts: resH.stmts <> [ PhpAssign hVar resH.expr ]
          , inline: Nothing
          , hVar: Just hVar
          , nextId: resH.nextId + 1
          }
    tryPrep = case peelTco action of
      EffectDefer inner ->
        let
          resInner = translate effCtx handlerPrep.nextId inner
          valExpr = executeIfOpaque inner resInner.expr
        in
          { preStmts: []
          , tryStmts: resInner.stmts <> [ PhpAssign resVar valExpr ]
          , nextId: resInner.nextId
          }
      _ | isEffectNode action || isAllEffectBranch action ->
        let
          resAct = translate effCtx handlerPrep.nextId action
        in
          { preStmts: []
          , tryStmts: resAct.stmts <> [ PhpAssign resVar resAct.expr ]
          , nextId: resAct.nextId
          }
      _ ->
        let
          resAct = translateValue translate ctx handlerPrep.nextId action
          actVar = "__catch_act_" <> show resAct.nextId
          execExpr = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
            [ PhpVar actVar ]
        in
          { preStmts: resAct.stmts <> [ PhpAssign actVar resAct.expr ]
          , tryStmts: [ PhpAssign resVar execExpr ]
          , nextId: resAct.nextId + 1
          }
    catchRes = case handlerPrep.inline of
      Just { paramId, paramLvl, body: hBody } ->
        let
          oldName = localId paramId paramLvl
          catchCtx = effCtx
            { boundVars = Map.insert oldName errVar ctx.boundVars
            , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
            }
          hInner = case peelTco hBody of
            EffectDefer inner -> inner
            _ -> hBody
          resH = translate catchCtx tryPrep.nextId hInner
          valExpr = executeIfOpaque hInner resH.expr
        in
          { catchStmts: resH.stmts <> [ PhpAssign resVar valExpr ], nextId: resH.nextId }
      Nothing -> case handlerPrep.hVar of
        Just hv ->
          let
            execCall = PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
              [ PhpCall (PhpVar hv) [ PhpVar errVar ] ]
          in
            { catchStmts: [ PhpAssign resVar execCall ], nextId: tryPrep.nextId }
        Nothing ->
          { catchStmts: [ PhpAssign resVar PhpNull ], nextId: tryPrep.nextId }
  in
    { stmts: handlerPrep.preStmts <> tryPrep.preStmts
        <> [ PhpAssign resVar PhpNull, PhpTryCatch tryPrep.tryStmts errVar catchRes.catchStmts ]
    , expr: PhpVar resVar
    , nextId: catchRes.nextId
    }

translateDirectTailRec
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateDirectTailRec translate ctx nextId stepFn initArg =
  case matchSingleArgAbs stepFn of
    Just { paramId, paramLvl, body: stepBody } ->
      let
        loopLabel = "tco_eff_loop_" <> show nextId
        doneLabel = "tco_eff_done_" <> show nextId
        resVar = "__trec_res_" <> show nextId
        resInit = translateValue translate ctx (nextId + 1) initArg
        oldParam = localId paramId paramLvl
        paramVar = oldParam <> "_" <> show resInit.nextId
        stepCtx = (valueContext ctx)
          { boundVars = Map.insert oldParam paramVar ctx.boundVars
          , inEffectBlock = true
          }
        resStep = translateTailRecStep translate stepCtx paramVar loopLabel resVar doneLabel
          (resInit.nextId + 1)
          stepBody
        loopBlock =
          resInit.stmts
            <>
              [ PhpAssign paramVar resInit.expr
              , PhpAssign resVar PhpNull
              , PhpLabel loopLabel
              ]
            <> resStep.stmts
            <> [ PhpLabel doneLabel ]
      in
        { stmts: loopBlock, expr: PhpVar resVar, nextId: resStep.nextId }
    Nothing ->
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
        loopBlock =
          resFn.stmts <> fnBindStmts <> resInit.stmts <>
            [ PhpAssign stepVar (runStep resInit.expr)
            , PhpWhile (PhpInstanceOf (PhpVar stepVar) loopClass)
                [ PhpAssign stepVar (runStep (PhpPropertyAccess (PhpVar stepVar) "value0")) ]
            , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar stepVar) doneClass))
                [ PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__") ]
                []
            , PhpAssign resVar (PhpPropertyAccess (PhpVar stepVar) "value0")
            ]
      in
        { stmts: loopBlock, expr: PhpVar resVar, nextId: baseId + 1 }

-- | Lower `Foreign.Object.ST.poke k v m` inside an Effect/ST block directly
-- | into property assignment with NUL/`\x01` key escaping (zero thunk closure).
translateForeignObjectPoke
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
translateForeignObjectPoke translate ctx nextId kExpr vExpr objExpr =
  let
    resK = translateValue translate ctx nextId kExpr
    resV = translateValue translate ctx resK.nextId vExpr
    resObj = translateValue translate ctx resV.nextId objExpr
    baseId = resObj.nextId
    kVar = "__fo_k_" <> show baseId
    ekVar = "__fo_ek_" <> show baseId
    objVar = "__fo_obj_" <> show baseId
    escapeExpr = PhpRaw
      ( "($" <> kVar <> " !== '' && ($" <> kVar <> "[0] === \"\\0\" || $" <> kVar
          <> "[0] === \"\\x01\")) ? \"\\x01\" . $"
          <> kVar
          <> " : $"
          <> kVar
      )
  in
    { stmts:
        resK.stmts <> resV.stmts <> resObj.stmts <>
          [ PhpAssign kVar resK.expr
          , PhpAssign ekVar escapeExpr
          , PhpAssign objVar resObj.expr
          , PhpAssignExpr (PhpRaw ("($" <> objVar <> ")->{$" <> ekVar <> "}")) resV.expr
          ]
    , expr: PhpVar objVar
    , nextId: baseId + 1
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
    accVar = "__efm_acc_" <> show baseId
    srcVar = "__efm_src_" <> show baseId
    lenVar = "__efm_len_" <> show baseId
    iVar = "__efm_i_" <> show baseId
    incI = PhpAssign iVar (PhpBinOp "+" (PhpVar iVar) (PhpInt 1))
  in
    case matchTwoArgAbs fn of
      Just { p1Id, p1Lvl, p2Id, p2Lvl, body } ->
        let
          Tuple _ innerBody = unwrapDefer body
          oldAcc = localId p1Id p1Lvl
          oldX = localId p2Id p2Lvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = (valueContext ctx)
            { boundVars = Map.insert oldX xVar (Map.insert oldAcc accVar ctx.boundVars)
            , scalarRecordVars = Map.delete oldX (Map.delete oldAcc ctx.scalarRecordVars)
            , inEffectBlock = true
            }
          resBody = translate bodyCtx (baseId + 2) innerBody
          bodyExpr = executeIfOpaque innerBody resBody.expr
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                , PhpAssign iVar (PhpInt 0)
                , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                    ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                        <> resBody.stmts
                        <> [ PhpAssign accVar bodyExpr, incI ]
                    )
                ]
          , expr: PhpVar accVar
          , nextId: resBody.nextId
          }
      Nothing ->
        let
          resFn = translateValue translate ctx (baseId + 1) fn
          fnVar = "__efm_fn_" <> show resFn.nextId
        in
          { stmts:
              resInit.stmts <> resXs.stmts <> resFn.stmts <>
                [ PhpAssign fnVar resFn.expr
                , PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                , PhpAssign iVar (PhpInt 0)
                , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                    [ PhpAssign accVar
                        ( PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
                            [ PhpCall (PhpVar fnVar)
                                [ PhpVar accVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                            ]
                        )
                    , incI
                    ]
                ]
          , expr: PhpVar accVar
          , nextId: resFn.nextId + 1
          }
  where
  matchTwoArgAbs e = case peelTco e of
    Abs params body -> case NEA.toArray params of
      [ Tuple p1Id p1Lvl, Tuple p2Id p2Lvl ] -> Just { p1Id, p1Lvl, p2Id, p2Lvl, body }
      [ Tuple p1Id p1Lvl ] -> case matchSingleArgAbs body of
        Just { paramId: p2Id, paramLvl: p2Lvl, body: inner } ->
          Just { p1Id, p1Lvl, p2Id, p2Lvl, body: inner }
        Nothing -> Nothing
      _ -> Nothing
    UncurriedAbs [ Tuple p1Id p1Lvl, Tuple p2Id p2Lvl ] body ->
      Just { p1Id, p1Lvl, p2Id, p2Lvl, body }
    _ -> Nothing

translateRunEffect :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateRunEffect translate ctx nextId eff =
  let
    Tuple wasDefer inner = unwrapDefer eff
  in
    if wasDefer || isEffectNode inner then
      let
        res = translate ((valueContext ctx) { inEffectBlock = true }) nextId inner
      in
        { stmts: res.stmts
        , expr: executeIfOpaque inner res.expr
        , nextId: res.nextId
        }
    else
      let
        res = translateValue translate ctx nextId eff
      in
        { stmts: res.stmts
        , expr: PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect) [ res.expr ]
        , nextId: res.nextId
        }

translateForLoop
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
translateForLoop translate ctx nextId lo hi fn =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
    hiVar = "__eff_hi_" <> show resHi.nextId
    idAfterHi = resHi.nextId + 1
  in
    case matchSingleArgAbs fn of
      Just { paramId, paramLvl, body } ->
        let
          oldName = localId paramId paramLvl
          idxVar = oldName <> "_" <> show idAfterHi
          Tuple wasDefer innerBody = unwrapDefer body
          bodyCtx = (valueContext ctx)
            { boundVars = Map.insert oldName idxVar ctx.boundVars
            , inEffectBlock = true
            }
          resBody = translate bodyCtx (idAfterHi + 1) innerBody
          execStmt =
            if wasDefer then
              if isInertPhpExpr resBody.expr then [] else [ resBody.expr ]
            else discardEffectStmt innerBody resBody.expr
          loopStmts =
            resBody.stmts <> execStmt <>
              [ PhpAssign idxVar (PhpBinOp "+" (PhpVar idxVar) (PhpInt 1)) ]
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
      Nothing ->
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
                , PhpWhile (PhpBinOp "<" (PhpVar idxVar) (PhpVar hiVar))
                    [ callStmt
                    , PhpAssign idxVar (PhpBinOp "+" (PhpVar idxVar) (PhpInt 1))
                    ]
                ]
          , expr: PhpNull
          , nextId: resFn.nextId + 1
          }

translateForeachLoop
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateForeachLoop translate ctx nextId xs fn =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    xsVar = "__eff_xs_" <> show baseId
    lenVar = "__eff_len_" <> show baseId
    idxVar = "__eff_i_" <> show baseId
    idAfter = baseId + 1
  in
    case matchSingleArgAbs fn of
      Just { paramId, paramLvl, body } ->
        let
          oldName = localId paramId paramLvl
          elemVar = oldName <> "_" <> show idAfter
          Tuple wasDefer innerBody = unwrapDefer body
          bodyCtx = (valueContext ctx)
            { boundVars = Map.insert oldName elemVar ctx.boundVars
            , inEffectBlock = true
            }
          resBody = translate bodyCtx (idAfter + 1) innerBody
          execStmt =
            if wasDefer then
              if isInertPhpExpr resBody.expr then [] else [ resBody.expr ]
            else discardEffectStmt innerBody resBody.expr
          loopStmts =
            [ PhpAssign elemVar (PhpArrayIndex (PhpVar xsVar) (PhpVar idxVar)) ]
              <> resBody.stmts
              <> execStmt
              <> [ PhpAssign idxVar (PhpBinOp "+" (PhpVar idxVar) (PhpInt 1)) ]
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
      Nothing ->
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
                , PhpWhile (PhpBinOp "<" (PhpVar idxVar) (PhpVar lenVar))
                    [ callStmt
                    , PhpAssign idxVar (PhpBinOp "+" (PhpVar idxVar) (PhpInt 1))
                    ]
                ]
          , expr: PhpNull
          , nextId: resFn.nextId + 1
          }

translateWhileLoop
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
translateWhileLoop translate ctx nextId cond body =
  let
    Tuple condDefer condInner = unwrapDefer cond
    Tuple bodyDefer bodyInner = unwrapDefer body
    condInline = condDefer || isEffectNode condInner
    bodyInline = bodyDefer || isEffectNode bodyInner
    flagVar = "__eff_cond_" <> show nextId
    condPrep =
      if condInline then
        { preStmts: []
        , nextId: nextId + 1
        , eval: \nid ->
            let
              r = translate ((valueContext ctx) { inEffectBlock = true }) nid condInner
            in
              { stmts: r.stmts, expr: executeIfOpaque condInner r.expr, nextId: r.nextId }
        }
      else
        let
          r = translateValue translate ctx (nextId + 1) cond
          cVar = "__eff_cfn_" <> show r.nextId
        in
          { preStmts: r.stmts <> [ PhpAssign cVar r.expr ]
          , nextId: r.nextId + 1
          , eval: \nid ->
              { stmts: []
              , expr: PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect)
                  [ PhpVar cVar ]
              , nextId: nid
              }
          }
    bodyPrep =
      if bodyInline then
        { preStmts: []
        , nextId: condPrep.nextId
        , eval: \nid ->
            let
              r = translate ((valueContext ctx) { inEffectBlock = true }) nid bodyInner
              execStmt =
                if bodyDefer then
                  if isInertPhpExpr r.expr then [] else [ r.expr ]
                else discardEffectStmt bodyInner r.expr
            in
              { stmts: r.stmts <> execStmt, nextId: r.nextId }
        }
      else
        let
          r = translateValue translate ctx condPrep.nextId body
          bVar = "__eff_bfn_" <> show r.nextId
        in
          { preStmts: r.stmts <> [ PhpAssign bVar r.expr ]
          , nextId: r.nextId + 1
          , eval: \nid ->
              { stmts:
                  [ PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect) [ PhpVar bVar ]
                  ]
              , nextId: nid
              }
          }
    resCond = condPrep.eval bodyPrep.nextId
    resBody = bodyPrep.eval resCond.nextId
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

-- | Statement list to discard an effect's return value while preserving side effects.
discardEffectStmt :: TcoExpr -> PhpExpr -> Array PhpExpr
discardEffectStmt expr phpExpr =
  if not (isEffectNode expr) then
    [ executeIfOpaque expr phpExpr ]
  else if isInertPhpExpr phpExpr then []
  else [ phpExpr ]

isInertPhpExpr :: PhpExpr -> Boolean
isInertPhpExpr = case _ of
  PhpNull -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpVar _ -> true
  PhpGlobalVar (Just [ "Data", "Unit" ]) "unit" -> true
  _ -> false

--------------------------------------------------------------------------------
-- Effect / ST `tailRecM` lowering
--------------------------------------------------------------------------------

data DoneCont
  = DoneEnd
  | DoneLet (Maybe Ident) Level TcoExpr
  | DoneRaw (Maybe Ident) Level TcoExpr

type TailRecMatch =
  { stepFn :: TcoExpr
  , initArg :: TcoExpr
  , doneCont :: DoneCont
  }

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
      { paramId, paramLvl, body: stepBody } <- matchSingleArgAbs stepVal
      if totalUsagesOf (TcoLocal stepId stepLvl) (tcoAnalysisOf core) /= 2 then Nothing
      else do
        matched <- matchTailRecCore (Just stepLvl) core
        let
          loopLabel = "tco_eff_loop_" <> show nextId
          doneLabel = "tco_eff_done_" <> show nextId
          resVar = "__trec_res_" <> show nextId
          resInit = translateValue translate ctx (nextId + 1) matched.initArg
          oldParam = localId paramId paramLvl
          paramVar = oldParam <> "_" <> show resInit.nextId
          stepCtx = (valueContext ctx)
            { boundVars = Map.insert oldParam paramVar ctx.boundVars
            , inEffectBlock = true
            }
          resStep = translateTailRecStep translate stepCtx paramVar loopLabel resVar doneLabel
            (resInit.nextId + 1)
            stepBody
          loopBlock =
            resInit.stmts
              <>
                [ PhpAssign paramVar resInit.expr
                , PhpAssign resVar PhpNull
                , PhpLabel loopLabel
                ]
              <> resStep.stmts
              <> [ PhpLabel doneLabel ]
        pure (finishDoneCont translate ctx resStep.nextId resVar loopBlock matched.doneCont)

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
  | otherwise = do
      matched <- matchTailRecCore Nothing expr
      let
        resFn = translateValue translate ctx nextId matched.stepFn
        resInit = translateValue translate ctx resFn.nextId matched.initArg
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
        loopBlock =
          resFn.stmts <> fnBindStmts <> resInit.stmts <>
            [ PhpAssign stepVar (runStep resInit.expr)
            , PhpWhile (PhpInstanceOf (PhpVar stepVar) loopClass)
                [ PhpAssign stepVar (runStep (PhpPropertyAccess (PhpVar stepVar) "value0")) ]
            , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar stepVar) doneClass))
                [ PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__") ]
                []
            , PhpAssign resVar (PhpPropertyAccess (PhpVar stepVar) "value0")
            ]
      pure (finishDoneCont translate ctx (baseId + 1) resVar loopBlock matched.doneCont)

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

translateTailRecStep
  :: Translate
  -> TranslationContext
  -> String
  -> String
  -> String
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateTailRecStep translate ctx paramVar loopLabel resVar doneLabel nextId expr =
  case peelTco expr of
    EffectDefer inner ->
      translateTailRecStep translate ctx paramVar loopLabel resVar doneLabel nextId inner

    EffectPure val ->
      emitStepValue val

    EffectBind ident lvl val body ->
      let
        resVal = translate ((valueContext ctx) { inEffectBlock = true }) nextId val
        valExpr = executeIfOpaque val resVal.expr
      in
        if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
          let
            execStmt = discardEffectStmt val resVal.expr
            resBody = translateTailRecStep translate ctx paramVar loopLabel resVar doneLabel
              resVal.nextId
              body
          in
            { stmts: resVal.stmts <> execStmt <> resBody.stmts, nextId: resBody.nextId }
        else
          let
            oldName = localId ident lvl
            varName = oldName <> "_" <> show resVal.nextId
            newBound = Map.insert oldName varName ctx.boundVars
            resBody = translateTailRecStep translate (ctx { boundVars = newBound })
              paramVar
              loopLabel
              resVar
              doneLabel
              (resVal.nextId + 1)
              body
          in
            { stmts: resVal.stmts <> [ PhpAssign varName valExpr ] <> resBody.stmts
            , nextId: resBody.nextId
            }

    Let ident lvl val body ->
      if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
        translateTailRecStep translate ctx paramVar loopLabel resVar doneLabel nextId body
      else
        let
          oldName = localId ident lvl
          varName = oldName <> "_" <> show nextId
          resVal = translateValue translate ctx nextId val
          newBound = Map.insert oldName varName ctx.boundVars
          resBody = translateTailRecStep translate (ctx { boundVars = newBound })
            paramVar
            loopLabel
            resVar
            doneLabel
            (resVal.nextId + 1)
            body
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
                resB = translateTailRecStep translate ctx paramVar loopLabel resVar doneLabel
                  resCond.nextId
                  branchBody
              in
                { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
                , nextId: resB.nextId
                }
          )
          { stmts: [], nextId }
          (NEA.toArray pairs)
        resDef = translateTailRecStep translate ctx paramVar loopLabel resVar doneLabel acc.nextId
          def
      in
        { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }

    Fail msg ->
      { stmts: [ PhpThrow (PhpRaw ("\"" <> msg <> " at \" . __FILE__ . \":\" . __LINE__")) ]
      , nextId
      }

    _ ->
      let
        res = translate ((valueContext ctx) { inEffectBlock = true }) nextId expr
        stepExpr = executeIfOpaque expr res.expr
      in
        emitDynamicDispatch res.stmts stepExpr res.nextId
  where
  emitStepValue val = case peelTco val of
    CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
      [ Tuple _ nextArg ] ->
      let
        res = translateValue translate ctx nextId nextArg
      in
        { stmts: res.stmts <> [ PhpAssign paramVar res.expr, PhpGoto loopLabel ]
        , nextId: res.nextId
        }
    CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Done")) _ _ _
      [ Tuple _ doneVal ] ->
      let
        res = translateValue translate ctx nextId doneVal
      in
        { stmts: res.stmts <> [ PhpAssign resVar res.expr, PhpGoto doneLabel ]
        , nextId: res.nextId
        }
    _ ->
      let
        res = translateValue translate ctx nextId val
      in
        emitDynamicDispatch res.stmts res.expr res.nextId

  emitDynamicDispatch preStmts stepExpr nid =
    let
      tmp = "__trec_dyn_" <> show nid
    in
      { stmts:
          preStmts <>
            [ PhpAssign tmp stepExpr
            , PhpIf (PhpInstanceOf (PhpVar tmp) loopClass)
                [ PhpAssign paramVar (PhpPropertyAccess (PhpVar tmp) "value0")
                , PhpGoto loopLabel
                ]
                []
            , PhpIf (PhpInstanceOf (PhpVar tmp) doneClass)
                [ PhpAssign resVar (PhpPropertyAccess (PhpVar tmp) "value0")
                , PhpGoto doneLabel
                ]
                []
            , PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__")
            ]
      , nextId: nid + 1
      }

matchTailRecCore :: Maybe Level -> TcoExpr -> Maybe TailRecMatch
matchTailRecCore mbStepLvl expr = case peelTco expr of
  EffectBind _ v0Lvl initCall afterInit -> do
    Tuple stepFn1 initArg <- matchSingleArgCall initCall
    case mbStepLvl of
      Just expectedLvl ->
        if isLocalTco expectedLvl stepFn1 then pure unit else Nothing
      Nothing -> pure unit
    case peelTco afterInit of
      EffectBind _ rLvl refNewExpr afterNew -> do
        case peelTco refNewExpr of
          PrimEffect (EffectRefNew v0Ref) | isLocalTco v0Lvl v0Ref -> pure unit
          _ -> Nothing
        if countTcoLevel v0Lvl afterNew /= 0 then Nothing else pure unit
        case peelTco afterNew of
          EffectBind _ _ loopCall afterLoop -> do
            case peelTco afterLoop of
              EffectBind finalId finalLvl refReadExpr cont -> do
                case peelTco refReadExpr of
                  PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef -> pure unit
                  _ -> Nothing
                if countTcoLevel rLvl cont /= 0 then Nothing else pure unit
                if matchTailRecLoop rLvl stepFn1 loopCall then
                  Just
                    { stepFn: stepFn1
                    , initArg
                    , doneCont: classifyDoneCont finalId finalLvl cont
                    }
                else Nothing
              _ -> Nothing
          _ -> Nothing
      _ -> Nothing
  _ -> Nothing

matchTailRecLoop :: Level -> TcoExpr -> TcoExpr -> Boolean
matchTailRecLoop rLvl stepFn1 loopCall =
  let
    Tuple head args = flattenAnyCall loopCall
  in
    case peelTco head, args of
      Var (Qualified (Just (ModuleName "Effect")) (Ident "untilE")), [ body ] ->
        matchUntilLoopBody rLvl stepFn1 (sndDefer body)
      Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "while")),
      [ condBody, loopBody ] ->
        matchStWhileCond rLvl (sndDefer condBody) && matchStWhileBody rLvl stepFn1
          (sndDefer loopBody)
      _, _ -> false
  where
  sndDefer e = case unwrapDefer e of
    Tuple _ inner -> inner

matchUntilLoopBody :: Level -> TcoExpr -> TcoExpr -> Boolean
matchUntilLoopBody rLvl stepFn1 body = case peelTco body of
  EffectBind _ curLvl refReadExpr branchExpr ->
    case peelTco refReadExpr of
      PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
        matchStepBranch rLvl stepFn1 curLvl true branchExpr
      _ -> false
  _ -> false

matchStWhileCond :: Level -> TcoExpr -> Boolean
matchStWhileCond rLvl condBody = case peelTco condBody of
  EffectBind _ sLvl refReadExpr rest ->
    case peelTco refReadExpr of
      PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
        let
          Tuple targetLvl inner = peelLocalAlias sLvl rest
        in
          case peelTco inner of
            EffectPure checkExpr ->
              let
                Tuple targetLvl2 checkInner = peelLocalAlias targetLvl checkExpr
              in
                isStepTagCheck "Loop" targetLvl2 checkInner
            _ -> false
      _ -> false
  _ -> false

matchStWhileBody :: Level -> TcoExpr -> TcoExpr -> Boolean
matchStWhileBody rLvl stepFn1 body = case peelTco body of
  EffectBind _ curLvl refReadExpr branchExpr ->
    case peelTco refReadExpr of
      PrimEffect (EffectRefRead rRef) | isLocalTco rLvl rRef ->
        matchStepBranch rLvl stepFn1 curLvl false branchExpr
      _ -> false
  _ -> false

matchStepBranch :: Level -> TcoExpr -> Level -> Boolean -> TcoExpr -> Boolean
matchStepBranch rLvl stepFn1 curLvl isUntil branchExpr =
  let
    Tuple targetLvl inner = peelLocalAlias curLvl branchExpr
  in
    case peelTco inner of
      Branch pairs def | isFailTco def -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ] ->
          isStepTagCheck "Loop" targetLvl c1
            && isStepTagCheck "Done" targetLvl c2
            && matchLoopArm rLvl stepFn1 targetLvl isUntil b1
            && matchDoneArm isUntil b2
        _ -> false
      _ -> false

matchLoopArm :: Level -> TcoExpr -> Level -> Boolean -> TcoExpr -> Boolean
matchLoopArm rLvl stepFn1 curLvl isUntil arm = case peelTco arm of
  EffectBind _ eLvl stepCall afterCall ->
    case matchSingleArgCall stepCall of
      Just (Tuple stepFn2 loopArg)
        | sameStepFn stepFn1 stepFn2 && isStepValue0 "Loop" curLvl loopArg ->
            case peelTco afterCall of
              EffectBind _ _ writeExpr retExpr ->
                case peelTco writeExpr of
                  PrimEffect (EffectRefWrite rRef eRef)
                    | isLocalTco rLvl rRef && isLocalTco eLvl eRef ->
                        case peelTco retExpr of
                          EffectPure retVal ->
                            if isUntil then isBoolLit false retVal else true
                          _ -> false
                  _ -> false
              _ -> false
      _ -> false
  _ -> false

matchDoneArm :: Boolean -> TcoExpr -> Boolean
matchDoneArm isUntil arm = case peelTco arm of
  EffectPure retVal -> if isUntil then isBoolLit true retVal else true
  _ -> false

classifyDoneCont :: Maybe Ident -> Level -> TcoExpr -> DoneCont
classifyDoneCont finalId finalLvl cont = case peelTco cont of
  EffectPure inner | isExtractDone finalLvl inner -> DoneEnd
  Let bindId bindLvl val rest
    | isExtractDone finalLvl val && countTcoLevel finalLvl rest == 0 ->
        DoneLet bindId bindLvl rest
  _ -> DoneRaw finalId finalLvl cont

isExtractDone :: Level -> TcoExpr -> Boolean
isExtractDone finalLvl expr =
  let
    Tuple targetLvl inner = peelLocalAlias finalLvl expr
  in
    case peelTco inner of
      Branch pairs def | isFailTco def -> case NEA.toArray pairs of
        [ Pair cond body ] ->
          isStepTagCheck "Done" targetLvl cond && isStepValue0 "Done" targetLvl body
        _ -> false
      _ -> false

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

peelTco :: TcoExpr -> BackendSyntax TcoExpr
peelTco (TcoExpr _ syntax) = case syntax of
  Typed _ inner -> peelTco inner
  Syn.TypeApp inner _ -> peelTco inner
  other -> other

unwrapDefer :: TcoExpr -> Tuple Boolean TcoExpr
unwrapDefer expr = case peelTco expr of
  EffectDefer inner -> Tuple true inner
  _ -> Tuple false expr

flattenAnyCall :: TcoExpr -> Tuple TcoExpr (Array TcoExpr)
flattenAnyCall expr = case peelTco expr of
  App fn args ->
    let
      Tuple innerFn innerArgs = flattenAnyCall fn
    in
      Tuple innerFn (innerArgs <> NEA.toArray args)
  UncurriedApp fn args ->
    let
      Tuple innerFn innerArgs = flattenAnyCall fn
    in
      Tuple innerFn (innerArgs <> args)
  _ -> Tuple expr []

matchSingleArgCall :: TcoExpr -> Maybe (Tuple TcoExpr TcoExpr)
matchSingleArgCall expr = case flattenAnyCall expr of
  Tuple fn [ arg ] -> Just (Tuple fn arg)
  _ -> Nothing

matchSingleArgAbs :: TcoExpr -> Maybe { paramId :: Maybe Ident, paramLvl :: Level, body :: TcoExpr }
matchSingleArgAbs expr = case peelTco expr of
  Abs params body -> case NEA.toArray params of
    [ Tuple paramId paramLvl ] -> Just { paramId, paramLvl, body }
    _ -> Nothing
  UncurriedAbs [ Tuple paramId paramLvl ] body -> Just { paramId, paramLvl, body }
  _ -> Nothing

peelLocalAlias :: Level -> TcoExpr -> Tuple Level TcoExpr
peelLocalAlias lvl expr = case peelTco expr of
  Let _ aliasLvl val inner | isLocalTco lvl val -> peelLocalAlias aliasLvl inner
  _ -> Tuple lvl expr

isLocalTco :: Level -> TcoExpr -> Boolean
isLocalTco target expr = case peelTco expr of
  Local _ l -> l == target
  _ -> false

sameStepFn :: TcoExpr -> TcoExpr -> Boolean
sameStepFn a b = case peelTco a, peelTco b of
  Local _ l1, Local _ l2 -> l1 == l2
  Var q1, Var q2 -> q1 == q2
  _, _ -> false

isStepTagCheck :: String -> Level -> TcoExpr -> Boolean
isStepTagCheck tag targetLvl expr = case peelTco expr of
  PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident name))) arg) ->
    name == tag && isLocalTco targetLvl arg
  _ -> false

isStepValue0 :: String -> Level -> TcoExpr -> Boolean
isStepValue0 tag targetLvl expr = case peelTco expr of
  Accessor arg
    ( GetCtorField (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident name)) _ _ _
        "value0"
        _
    ) ->
    name == tag && isLocalTco targetLvl arg
  _ -> false

isFailTco :: TcoExpr -> Boolean
isFailTco expr = case peelTco expr of
  Fail _ -> true
  _ -> false

isBoolLit :: Boolean -> TcoExpr -> Boolean
isBoolLit expected expr = case peelTco expr of
  Lit (LitBoolean b) -> b == expected
  _ -> false

countTcoLevel :: Level -> TcoExpr -> Int
countTcoLevel target (TcoExpr _ syntax) = case syntax of
  Local _ l -> if l == target then 1 else 0
  Let _ l val body ->
    countTcoLevel target val + (if l == target then 0 else countTcoLevel target body)
  EffectBind _ l val body ->
    countTcoLevel target val + (if l == target then 0 else countTcoLevel target body)
  Abs params body ->
    if Array.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then 0
    else countTcoLevel target body
  UncurriedAbs params body ->
    if Array.any (\(Tuple _ l) -> l == target) params then 0 else countTcoLevel target body
  UncurriedEffectAbs params body ->
    if Array.any (\(Tuple _ l) -> l == target) params then 0 else countTcoLevel target body
  LetRec l binds body ->
    if l == target then 0
    else foldl (\acc (Tuple _ v) -> acc + countTcoLevel target v) 0 (NEA.toArray binds)
      + countTcoLevel target body
  other -> foldl (\acc child -> acc + countTcoLevel target child) 0 other
