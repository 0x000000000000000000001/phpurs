-- | Direct lowering and point-free pipeline fusion for
-- | `Control.Semigroupoid.composeImpl` (2-arg and 3-arg calls).
module Phpurs.CodeGen.Loops.ArrayLoops.Compose
  ( lowerCompose2
  , lowerCompose3
  , tryFuseCompose
  ) where

import Prelude

import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, closureCaptures, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.FoldFuse
  ( FoldLoopResult
  , emitFoldProducer
  , matchFoldProducer1
  )
import Phpurs.CodeGen.Loops.ArrayLoops.Map (emitFusedMapMapStmts)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (matchCall1, matchCall2)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , bindCalleeIfComplex
  , matchOneArgAbs
  , matchTwoArgAbs
  )
import Phpurs.CodeGen.Types (extractFuncType, getRetType)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

-- | Lower saturated `composeImpl f g x` directly into `$f($g($x))`.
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

-- | Attempt to fuse a point-free 2-arg `composeImpl outer inner` pipeline
-- | (`foldlArray <<< map/filter/mapWithIndex` or `arrayMap <<< arrayMap`) into
-- | a single-pass closure.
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
    Just { a: foldFn, b: initArg } | Just foldAbs <- matchTwoArgAbs foldFn -> do
      producer <- matchFoldProducer1 inner
      pure
        ( buildFusedFoldClosure translate ctx nextId wholeExpr initArg
            (\c nid iv sv -> emitFoldProducer translate c nid producer foldAbs iv sv)
        )
    _ ->
      case matchCall1 "Data.Functor" "arrayMap" outer, matchCall1 "Data.Functor" "arrayMap" inner of
        Just outerFn, Just innerFn
          | Just outerAbs <- matchOneArgAbs outerFn
          , Just innerAbs <- matchOneArgAbs innerFn ->
              Just (lowerFusedComposeMapMap translate ctx nextId wholeExpr outerAbs innerAbs)
        _, _ -> Nothing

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
    fused = emitFusedMapMapStmts translate ctx (nextId + 1) xsVar outerAbs innerAbs
    useVars = closureCaptures ctx wholeExpr
  in
    { stmts: []
    , expr: PhpFunction useVars [ { name: xsVar, type_: "" } ] ""
        (fused.stmts <> [ PhpReturn (PhpVar fused.outVar) ])
    , nextId: fused.nextId
    }

-- | Constants and globals that need neither pre-binding nor closure capture.
isClosureConstantExpr :: PhpExpr -> Boolean
isClosureConstantExpr = case _ of
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpGlobalVar _ _ -> true
  _ -> false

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
    initNeedBind = not (isClosureConstantExpr resInit.expr)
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

-- | Lower un-fused 2-arg `composeImpl f g` into a direct closure preserving
-- | the inferred PHP return type hint for downstream native-call optimization.
lowerCompose2
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerCompose2 translate ctx nextId wholeExpr f g =
  let
    resF = translateValue translate ctx nextId f
    resG = translateValue translate ctx resF.nextId g
    baseId = resG.nextId
    xVar = "__cmp_x_" <> show baseId
    bf = bindCalleeIfComplex ("__cmp_f_" <> show baseId) resF.expr
    bg = bindCalleeIfComplex ("__cmp_g_" <> show baseId) resG.expr
    caps = Array.fromFoldable $ Set.fromFoldable $ Array.catMaybes [ bf.captureVar, bg.captureVar ]
    retType = case getRetType 1 (extractFuncType wholeExpr) of
      "" -> getRetType 1 (extractFuncType f)
      r -> r
  in
    { stmts: resF.stmts <> resG.stmts <> bf.stmts <> bg.stmts
    , expr: PhpFunction caps [ { name: xVar, type_: "" } ] retType
        [ PhpReturn (PhpCall bf.expr [ PhpCall bg.expr [ PhpVar xVar ] ]) ]
    , nextId: baseId + 1
    }
