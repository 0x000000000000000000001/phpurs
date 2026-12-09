-- | Direct lowering and point-free pipeline fusion for
-- | `Control.Semigroupoid.composeImpl` (2-arg and 3-arg calls).
module Phpurs.CodeGen.Loops.ArrayLoops.Compose
  ( lowerCompose2
  , lowerCompose3
  , tryFuseCompose
  ) where

import Prelude

import Data.Array as Array
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, closureCaptures, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.FoldFuse
  ( FoldLoopResult
  , emitFoldlArrayMap
  , emitFoldlFilter
  , emitFoldlMapWithIndex
  , emitFoldlMapWithIndexTuple
  )
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( incStmt
  , isTupleCtor
  , matchCall1
  , matchCall2
  , normalizeIterableStmt
  , pushStmt
  )
import Phpurs.CodeGen.Loops.Common (OneArgAbs, TwoArgAbs, matchOneArgAbs, matchTwoArgAbs)
import Phpurs.CodeGen.Types (extractFuncType, getRetType)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

lowerCompose3
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerCompose3 translate ctx nextId f g x =
  let
    resF = translateValue translate ctx nextId f
    resG = translateValue translate ctx resF.nextId g
    resX = translateValue translate ctx resG.nextId x
  in
    { stmts: resF.stmts <> resG.stmts <> resX.stmts
    , expr: PhpCall resF.expr [ PhpCall resG.expr [ resX.expr ] ]
    , nextId: resX.nextId
    }

tryFuseCompose
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryFuseCompose translate ctx nextId wholeExpr outer inner =
  case matchCall2 "Data.Foldable" "foldlArray" outer of
    Just { a: foldFn, b: initArg } | Just foldAbs <- matchTwoArgAbs foldFn ->
      tryFuseComposeFoldl translate ctx nextId wholeExpr foldAbs initArg inner
    _ ->
      case matchCall1 "Data.Functor" "arrayMap" outer, matchCall1 "Data.Functor" "arrayMap" inner of
        Just outerFn, Just innerFn
          | Just outerAbs <- matchOneArgAbs outerFn
          , Just innerAbs <- matchOneArgAbs innerFn ->
              Just (lowerFusedComposeMapMap translate ctx nextId wholeExpr outerAbs innerAbs)
        _, _ -> Nothing

tryFuseComposeFoldl
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TwoArgAbs
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryFuseComposeFoldl translate ctx nextId wholeExpr foldAbs initArg inner =
  case matchCall1 "Data.FunctorWithIndex" "mapWithIndexArray" inner of
    Just mapFn | isTupleCtor mapFn ->
      Just
        ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
            (\c nid iv sv -> emitFoldlMapWithIndexTuple translate c nid foldAbs iv sv)
        )
    Just mapFn | Just mapAbs <- matchTwoArgAbs mapFn ->
      Just
        ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
            (\c nid iv sv -> emitFoldlMapWithIndex translate c nid foldAbs mapAbs iv sv)
        )
    _ -> case matchCall1 "Data.Functor" "arrayMap" inner of
      Just mapFn | Just mapAbs <- matchOneArgAbs mapFn ->
        Just
          ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
              (\c nid iv sv -> emitFoldlArrayMap translate c nid foldAbs mapAbs iv sv)
          )
      _ -> case matchCall1 "Data.Array" "filterImpl" inner of
        Just predFn | Just predAbs <- matchOneArgAbs predFn ->
          Just
            ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
                (\c nid iv sv -> emitFoldlFilter translate c nid foldAbs predAbs iv sv)
            )
        _ -> Nothing

lowerFusedComposeMapMap
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> OneArgAbs
  -> OneArgAbs
  -> TranslationResult
lowerFusedComposeMapMap translate ctx nextId wholeExpr outerAbs innerAbs =
  let
    xsVar = "__al_xs_" <> show nextId
    baseId = nextId + 1
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldIn = localId innerAbs.pId innerAbs.pLvl
    inVar = oldIn <> "_" <> show (baseId + 1)
    inCtx = (valueContext ctx)
      { boundVars = Map.insert oldIn inVar ctx.boundVars
      , scalarRecordVars = Map.delete oldIn ctx.scalarRecordVars
      }
    resIn = translateValue translate inCtx (baseId + 2) innerAbs.body
    oldOut = localId outerAbs.pId outerAbs.pLvl
    outP = oldOut <> "_" <> show resIn.nextId
    outCtx = (valueContext ctx)
      { boundVars = Map.insert oldOut outP ctx.boundVars
      , scalarRecordVars = Map.delete oldOut ctx.scalarRecordVars
      }
    resOut = translateValue translate outCtx (resIn.nextId + 1) outerAbs.body
    useVars = closureCaptures ctx wholeExpr
    fnBody =
      [ normalizeIterableStmt xsVar
      , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar xsVar ])
      , PhpAssign outVar (PhpArray [])
      , PhpAssign iVar (PhpInt 0)
      , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
          ( [ PhpAssign inVar (PhpArrayIndex (PhpVar xsVar) (PhpVar iVar)) ]
              <> resIn.stmts
              <> [ PhpAssign outP resIn.expr ]
              <> resOut.stmts
              <> [ pushStmt outVar resOut.expr, incStmt iVar ]
          )
      , PhpReturn (PhpVar outVar)
      ]
  in
    { stmts: []
    , expr: PhpFunction useVars [ { name: xsVar, type_: "" } ] "" fnBody
    , nextId: resOut.nextId
    }

buildFusedFoldClosure
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> (TranslationContext -> Int -> PhpExpr -> PhpExpr -> FoldLoopResult)
  -> TranslationResult
buildFusedFoldClosure translate ctx nextId wholeExpr initArg emitLoop =
  let
    resInit = translateValue translate ctx nextId initArg
    baseId = resInit.nextId
    xsVar = "__al_xs_" <> show baseId
    initNeedBind = case resInit.expr of
      PhpInt _ -> false
      PhpNumber _ -> false
      PhpString _ -> false
      PhpBoolean _ -> false
      PhpNull -> false
      PhpGlobalVar _ _ -> false
      _ -> true
    initVar = "__al_init_" <> show baseId
    initStmts =
      if initNeedBind then resInit.stmts <> [ PhpAssign initVar resInit.expr ] else resInit.stmts
    initExprInClosure = if initNeedBind then PhpVar initVar else resInit.expr
    baseCaps = closureCaptures ctx wholeExpr
    useVars =
      if initNeedBind then
        Array.fromFoldable (Set.insert initVar (Set.fromFoldable baseCaps))
      else
        baseCaps
    loopRes = emitLoop ctx (baseId + 1) initExprInClosure (PhpVar xsVar)
  in
    { stmts: initStmts
    , expr: PhpFunction useVars [ { name: xsVar, type_: "" } ] ""
        (loopRes.stmts <> [ PhpReturn (PhpVar loopRes.accVar) ])
    , nextId: loopRes.nextId
    }

lowerCompose2
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerCompose2 translate ctx nextId wholeExpr f g =
  let
    resF = translateValue translate ctx nextId f
    resG = translateValue translate ctx resF.nextId g
    baseId = resG.nextId
    xVar = "__cmp_x_" <> show baseId
    bindOperand suffix expr = case expr of
      PhpVar v -> { stmts: [], ref: expr, cap: Just v }
      PhpGlobalVar _ _ -> { stmts: [], ref: expr, cap: Nothing }
      _ ->
        let
          tmp = "__cmp_" <> suffix <> "_" <> show baseId
        in
          { stmts: [ PhpAssign tmp expr ], ref: PhpVar tmp, cap: Just tmp }
    bf = bindOperand "f" resF.expr
    bg = bindOperand "g" resG.expr
    caps = Array.fromFoldable $ Set.fromFoldable $ Array.catMaybes [ bf.cap, bg.cap ]
    retType = case getRetType 1 (extractFuncType wholeExpr) of
      "" -> getRetType 1 (extractFuncType f)
      r -> r
  in
    { stmts: resF.stmts <> resG.stmts <> bf.stmts <> bg.stmts
    , expr: PhpFunction caps [ { name: xVar, type_: "" } ] retType
        [ PhpReturn (PhpCall bf.ref [ PhpCall bg.ref [ PhpVar xVar ] ]) ]
    , nextId: baseId + 1
    }
