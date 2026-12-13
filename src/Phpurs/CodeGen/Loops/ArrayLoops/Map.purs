-- | Direct PHP `while` loop lowering for `arrayMap` (with map-map fusion),
-- | `mapWithIndexArray`, and `Control.Bind.arrayBind`.
module Phpurs.CodeGen.Loops.ArrayLoops.Map
  ( emitFusedMapMapStmts
  , lowerArrayBind
  , lowerArrayMap
  , lowerArrayMapVar
  , lowerMapWithIndex
  , lowerMapWithIndexTuple
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (matchCall2, normalizeIterableStmt)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , TwoArgAbs
  , bindLoopVar
  , bindLoopVars
  , incStmt
  , matchOneArgAbs
  , peelTco
  , pushStmt
  , tupleClass
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Pair(..))

-- | Lower `Data.Functor.arrayMap outerAbs xs`, fusing adjacent `arrayMap`
-- | calls into a single pass without intermediate array allocation.
lowerArrayMap
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerArrayMap translate ctx nextId outerAbs xs =
  case matchCall2 "Data.Functor" "arrayMap" xs of
    Just { a: innerFn, b: innerXs }
      | Just innerAbs <- matchOneArgAbs innerFn ->
          lowerFusedMapMap translate ctx nextId outerAbs innerAbs innerXs
    _ ->
      let
        resXs = translateValue translate ctx nextId xs
        baseId = resXs.nextId
        srcVar = "__al_src_" <> show baseId
        lenVar = "__al_len_" <> show baseId
        outVar = "__al_out_" <> show baseId
        iVar = "__al_i_" <> show baseId
        oldP = localId outerAbs.pId outerAbs.pLvl
        pVar = oldP <> "_" <> show (baseId + 1)
        bodyCtx = bindLoopVar oldP pVar (valueContext ctx)
        resBody = translateValue translate bodyCtx (baseId + 2) outerAbs.body
      in
        { stmts:
            resXs.stmts <>
              [ PhpAssign srcVar resXs.expr
              , normalizeIterableStmt srcVar
              , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign outVar (PhpArray [])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  ( [ PhpAssign pVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                      <> resBody.stmts
                      <> [ pushStmt outVar resBody.expr, incStmt iVar ]
                  )
              ]
        , expr: PhpVar outVar
        , nextId: resBody.nextId
        }

lowerFusedMapMap
  :: Translate
  -> TranslationContext
  -> Int
  -> OneArgAbs
  -> OneArgAbs
  -> TcoExpr
  -> TranslationResult
lowerFusedMapMap translate ctx nextId outerAbs innerAbs innerXs =
  let
    resXs = translateValue translate ctx nextId innerXs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    fused = emitFusedMapMapStmts translate ctx baseId srcVar outerAbs innerAbs
  in
    { stmts: resXs.stmts <> [ PhpAssign srcVar resXs.expr ] <> fused.stmts
    , expr: PhpVar fused.outVar
    , nextId: fused.nextId
    }

-- | Emit the fused single-pass loop body for `arrayMap outerAbs <<< arrayMap innerAbs`
-- | reading from already-bound PHP variable `$srcVar`. Shared between direct
-- | nested `arrayMap` calls and point-free `composeImpl` fusion.
emitFusedMapMapStmts
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> OneArgAbs
  -> OneArgAbs
  -> { stmts :: Array PhpExpr, outVar :: String, nextId :: Int }
emitFusedMapMapStmts translate ctx baseId srcVar outerAbs innerAbs =
  let
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldIn = localId innerAbs.pId innerAbs.pLvl
    inVar = oldIn <> "_" <> show (baseId + 1)
    inCtx = bindLoopVar oldIn inVar (valueContext ctx)
    resIn = translateValue translate inCtx (baseId + 2) innerAbs.body
    oldOut = localId outerAbs.pId outerAbs.pLvl
    outP = oldOut <> "_" <> show resIn.nextId
    outCtx = bindLoopVar oldOut outP (valueContext ctx)
    resOut = translateValue translate outCtx (resIn.nextId + 1) outerAbs.body
  in
    { stmts:
        [ normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign outVar (PhpArray [])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign inVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resIn.stmts
                <> [ PhpAssign outP resIn.expr ]
                <> resOut.stmts
                <> [ pushStmt outVar resOut.expr, incStmt iVar ]
            )
        ]
    , outVar
    , nextId: resOut.nextId
    }

-- | Lower `Data.Functor.arrayMap fn xs` when `fn` is a top-level function ref.
lowerArrayMapVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerArrayMapVar translate ctx nextId fn xs =
  let
    resFn = translateValue translate ctx nextId fn
    resXs = translateValue translate ctx resFn.nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar (PhpCall resFn.expr [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

-- | Lower `Data.FunctorWithIndex.mapWithIndexArray` for an inline 2-arg lambda.
-- | Assumes dense 0-indexed PureScript arrays (omits `normalizeIterableStmt`).
lowerMapWithIndex
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TranslationResult
lowerMapWithIndex translate ctx nextId abs2 xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldI = localId abs2.p1Id abs2.p1Lvl
    oldX = localId abs2.p2Id abs2.p2Lvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVars [ Tuple oldI iVar, Tuple oldX xVar ] (valueContext ctx)
    resBody = translateValue translate bodyCtx (baseId + 2) abs2.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> resBody.stmts
                  <> [ pushStmt outVar resBody.expr, incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: resBody.nextId
    }

-- | Lower `Data.FunctorWithIndex.mapWithIndexArray Tuple xs` directly without
-- | curried constructor wrapper calls. Assumes dense 0-indexed PureScript arrays.
lowerMapWithIndexTuple
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerMapWithIndexTuple translate ctx nextId xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              [ pushStmt outVar
                  (PhpNew tupleClass [ PhpVar iVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
              , incStmt iVar
              ]
          ]
    , expr: PhpVar outVar
    , nextId: baseId + 1
    }

-- | Lower `Control.Bind.arrayBind xs abs1` into flat `while` loops, deforesting
-- | callbacks whose every return leaf is a literal array (e.g. PBO-inlined
-- | `mapMaybe` / `filter` / fixed-arity `concatMap`).
lowerArrayBind
  :: Translate -> TranslationContext -> Int -> TcoExpr -> OneArgAbs -> TranslationResult
lowerArrayBind translate ctx nextId xs abs1 =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    outVar = "__al_out_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldP = localId abs1.pId abs1.pLvl
    pVar = oldP <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVar oldP pVar (valueContext ctx)
    Tuple loopBodyStmts nextOutId =
      case lowerLitArrayBindBody translate bodyCtx (baseId + 2) outVar abs1.body of
        Just direct -> Tuple direct.stmts direct.nextId
        Nothing ->
          let
            subVar = "__al_sub_" <> show baseId
            slenVar = "__al_slen_" <> show baseId
            jVar = "__al_j_" <> show baseId
            resBody = translateValue translate bodyCtx (baseId + 2) abs1.body
          in
            Tuple
              ( resBody.stmts <>
                  [ PhpAssign subVar resBody.expr
                  , PhpAssign slenVar (PhpNamedCall "\\count" [ PhpVar subVar ])
                  , PhpAssign jVar (PhpInt 0)
                  , PhpWhile (PhpBinOp "<" (PhpVar jVar) (PhpVar slenVar))
                      [ pushStmt outVar (PhpArrayIndex (PhpVar subVar) (PhpVar jVar))
                      , incStmt jVar
                      ]
                  ]
              )
              resBody.nextId
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , normalizeIterableStmt srcVar
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign pVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> loopBodyStmts
                  <> [ incStmt iVar ]
              )
          ]
    , expr: PhpVar outVar
    , nextId: nextOutId
    }

lowerLitArrayBindBody
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> TcoExpr
  -> Maybe { stmts :: Array PhpExpr, nextId :: Int }
lowerLitArrayBindBody translate ctx nextId outVar expr = case peelTco expr of
  Lit (LitArray elems) ->
    let
      step acc el =
        let
          r = translateValue translate ctx acc.nextId el
        in
          { stmts: acc.stmts <> r.stmts <> [ pushStmt outVar r.expr ], nextId: r.nextId }
    in
      Just (foldl step { stmts: [], nextId } elems)
  Let mbId lvl val body ->
    let
      rVal = translateValue translate ctx nextId val
      oldV = localId mbId lvl
      vVar = oldV <> "_" <> show rVal.nextId
      bodyCtx = bindLoopVar oldV vVar ctx
    in
      map
        ( \rBody ->
            { stmts: rVal.stmts <> [ PhpAssign vVar rVal.expr ] <> rBody.stmts
            , nextId: rBody.nextId
            }
        )
        (lowerLitArrayBindBody translate bodyCtx (rVal.nextId + 1) outVar body)
  Branch pairs def -> lowerLitArrayBranch translate ctx nextId outVar (NEA.toArray pairs) def
  _ -> Nothing

lowerLitArrayBranch
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> Array (Pair TcoExpr)
  -> TcoExpr
  -> Maybe { stmts :: Array PhpExpr, nextId :: Int }
lowerLitArrayBranch translate ctx nextId outVar pairs def = case pairs of
  [ Pair cond thenBody ] -> do
    let rCond = translateValue translate ctx nextId cond
    rThen <- lowerLitArrayBindBody translate ctx rCond.nextId outVar thenBody
    case peelTco def of
      Fail _ ->
        Just
          { stmts: rCond.stmts <>
              [ PhpIf rCond.expr rThen.stmts
                  [ PhpThrow (PhpNew "\\Exception" [ PhpString "Failed pattern match" ]) ]
              ]
          , nextId: rThen.nextId
          }
      _ -> do
        rElse <- lowerLitArrayBindBody translate ctx rThen.nextId outVar def
        Just
          { stmts: rCond.stmts <> [ PhpIf rCond.expr rThen.stmts rElse.stmts ]
          , nextId: rElse.nextId
          }
  _ -> do
    let endLbl = "end_al_bind_" <> show nextId
    let
      step acc (Pair cond armBody) = do
        st <- acc
        let rCond = translateValue translate ctx st.nextId cond
        rArm <- lowerLitArrayBindBody translate ctx rCond.nextId outVar armBody
        Just
          { stmts: st.stmts <> rCond.stmts <>
              [ PhpIf rCond.expr (rArm.stmts <> [ PhpGoto endLbl ]) [] ]
          , nextId: rArm.nextId
          }
    afterPairs <- foldl step (Just { stmts: [], nextId: nextId + 1 }) pairs
    case peelTco def of
      Fail _ ->
        Just
          { stmts: afterPairs.stmts <>
              [ PhpThrow (PhpNew "\\Exception" [ PhpString "Failed pattern match" ])
              , PhpLabel endLbl
              ]
          , nextId: afterPairs.nextId
          }
      _ -> do
        rDef <- lowerLitArrayBindBody translate ctx afterPairs.nextId outVar def
        Just { stmts: afterPairs.stmts <> rDef.stmts <> [ PhpLabel endLbl ], nextId: rDef.nextId }
