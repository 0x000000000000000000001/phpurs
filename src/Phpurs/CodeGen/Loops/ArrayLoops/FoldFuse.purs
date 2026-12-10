-- | Fused single-pass `foldlArray` producer matchers and loop emitters for
-- | `mapWithIndexArray`, `arrayMap`, and `filterImpl` (shared between direct
-- | nested calls in `Fold` and point-free `composeImpl` pipelines in `Compose`).
module Phpurs.CodeGen.Loops.ArrayLoops.FoldFuse
  ( FoldLoopResult
  , FoldProducer
  , emitFoldProducer
  , matchFoldProducer1
  , matchFoldProducer2
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( isTupleCtor
  , matchCall1
  , matchCall2
  , normalizeIterableStmt
  , onlyTupleFields
  )
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , TwoArgAbs
  , bindLoopVar
  , bindLoopVars
  , bindScalarLoopVar
  , incStmt
  , matchOneArgAbs
  , matchTwoArgAbs
  , tupleClass
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)

type FoldLoopResult =
  { stmts :: Array PhpExpr
  , accVar :: String
  , nextId :: Int
  }

data FoldProducer
  = ProdMapWithIndexTuple
  | ProdMapWithIndex TwoArgAbs
  | ProdArrayMap OneArgAbs
  | ProdFilter OneArgAbs

-- | Match a 1-arg partially applied producer (`mapWithIndexArray fn`,
-- | `arrayMap fn`, or `filterImpl fn`) for point-free `composeImpl` fusion.
matchFoldProducer1 :: TcoExpr -> Maybe FoldProducer
matchFoldProducer1 expr =
  case matchCall1 "Data.FunctorWithIndex" "mapWithIndexArray" expr of
    Just mapFn -> matchMapWithIndexFn mapFn
    Nothing -> case matchCall1 "Data.Functor" "arrayMap" expr of
      Just mapFn -> ProdArrayMap <$> matchOneArgAbs mapFn
      Nothing -> case matchCall1 "Data.Array" "filterImpl" expr of
        Just predFn -> ProdFilter <$> matchOneArgAbs predFn
        Nothing -> Nothing

-- | Match a fully applied 2-arg producer (`mapWithIndexArray fn xs`,
-- | `arrayMap fn xs`, or `filterImpl fn xs`) for direct `foldlArray` fusion.
matchFoldProducer2 :: TcoExpr -> Maybe { producer :: FoldProducer, source :: TcoExpr }
matchFoldProducer2 expr =
  case matchCall2 "Data.FunctorWithIndex" "mapWithIndexArray" expr of
    Just { a: mapFn, b: source } -> map (\producer -> { producer, source })
      (matchMapWithIndexFn mapFn)
    Nothing -> case matchCall2 "Data.Functor" "arrayMap" expr of
      Just { a: mapFn, b: source } ->
        map (\abs1 -> { producer: ProdArrayMap abs1, source }) (matchOneArgAbs mapFn)
      Nothing -> case matchCall2 "Data.Array" "filterImpl" expr of
        Just { a: predFn, b: source } ->
          map (\abs1 -> { producer: ProdFilter abs1, source }) (matchOneArgAbs predFn)
        Nothing -> Nothing

matchMapWithIndexFn :: TcoExpr -> Maybe FoldProducer
matchMapWithIndexFn mapFn
  | isTupleCtor mapFn = Just ProdMapWithIndexTuple
  | Just mapAbs <- matchTwoArgAbs mapFn = Just (ProdMapWithIndex mapAbs)
  | otherwise = Nothing

-- | Emit the fused single-pass loop for a recognized producer feeding `foldAbs`.
emitFoldProducer
  :: Translate
  -> TranslationContext
  -> Int
  -> FoldProducer
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldProducer translate ctx baseId producer foldAbs initExpr srcExpr = case producer of
  ProdMapWithIndexTuple ->
    emitFoldlMapWithIndexTuple translate ctx baseId foldAbs initExpr srcExpr
  ProdMapWithIndex mapAbs ->
    emitFoldlMapWithIndex translate ctx baseId foldAbs mapAbs initExpr srcExpr
  ProdArrayMap mapAbs ->
    emitFoldlArrayMap translate ctx baseId foldAbs mapAbs initExpr srcExpr
  ProdFilter predAbs ->
    emitFoldlFilter translate ctx baseId foldAbs predAbs initExpr srcExpr

-- | Lower `foldlArray foldAbs init (mapWithIndexArray Tuple xs)`. When the fold
-- | body only reads `Tuple`'s `value0`/`value1` (`onlyTupleFields`), scalarize
-- | the tuple into `($i, $el)` with zero `Tuple` allocation; otherwise fall back
-- | to constructing the boxed `Tuple` inside the loop. Assumes dense PureScript
-- | arrays (matching `lowerMapWithIndexTuple`).
emitFoldlMapWithIndexTuple
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndexTuple translate ctx baseId foldAbs initExpr srcExpr =
  if onlyTupleFields foldAbs.p2Lvl foldAbs.body then
    emitFoldlMapWithIndexTupleScalar translate ctx baseId foldAbs initExpr srcExpr
  else
    emitFoldlMapWithIndexTupleBoxed translate ctx baseId foldAbs initExpr srcExpr

emitFoldlMapWithIndexTupleScalar
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndexTupleScalar translate ctx baseId foldAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    elVar = "__al_el_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldTup = localId foldAbs.p2Id foldAbs.p2Lvl
    tupMap = Map.insert "value1" elVar (Map.insert "value0" iVar Map.empty)
    bodyCtx = bindScalarLoopVar oldTup tupMap (bindLoopVar oldAcc accVar (valueContext ctx))
    resBody = translateValue translate bodyCtx (baseId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign elVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resBody.stmts
                <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resBody.nextId
    }

emitFoldlMapWithIndexTupleBoxed
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndexTupleBoxed translate ctx baseId foldAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldTup = localId foldAbs.p2Id foldAbs.p2Lvl
    tupVar = oldTup <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldTup tupVar ] (valueContext ctx)
    resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign tupVar
                  ( PhpNew tupleClass
                      [ PhpVar iVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                  )
              ]
                <> resBody.stmts
                <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resBody.nextId
    }

emitFoldlMapWithIndex
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> TwoArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlMapWithIndex translate ctx baseId foldAbs mapAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldMapI = localId mapAbs.p1Id mapAbs.p1Lvl
    oldMapX = localId mapAbs.p2Id mapAbs.p2Lvl
    mapXVar = oldMapX <> "_" <> show (baseId + 1)
    mapCtx = bindLoopVars [ Tuple oldMapI iVar, Tuple oldMapX mapXVar ] (valueContext ctx)
    resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldXVar = oldFoldX <> "_" <> show resMap.nextId
    foldCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldFoldX foldXVar ] (valueContext ctx)
    resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign mapXVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resMap.stmts
                <> [ PhpAssign foldXVar resMap.expr ]
                <> resFold.stmts
                <> [ PhpAssign accVar resFold.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }

emitFoldlArrayMap
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> OneArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlArrayMap translate ctx baseId foldAbs mapAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    oldMapX = localId mapAbs.pId mapAbs.pLvl
    mapXVar = oldMapX <> "_" <> show (baseId + 1)
    mapCtx = bindLoopVar oldMapX mapXVar (valueContext ctx)
    resMap = translateValue translate mapCtx (baseId + 2) mapAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldXVar = oldFoldX <> "_" <> show resMap.nextId
    foldCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldFoldX foldXVar ] (valueContext ctx)
    resFold = translateValue translate foldCtx (resMap.nextId + 1) foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign mapXVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resMap.stmts
                <> [ PhpAssign foldXVar resMap.expr ]
                <> resFold.stmts
                <> [ PhpAssign accVar resFold.expr, incStmt iVar ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }

emitFoldlFilter
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> OneArgAbs
  -> PhpExpr
  -> PhpExpr
  -> FoldLoopResult
emitFoldlFilter translate ctx baseId foldAbs predAbs initExpr srcExpr =
  let
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
    elVar = "__al_el_" <> show baseId
    predCtx = bindLoopVar (localId predAbs.pId predAbs.pLvl) elVar (valueContext ctx)
    resPred = translateValue translate predCtx (baseId + 1) predAbs.body
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldFoldX = localId foldAbs.p2Id foldAbs.p2Lvl
    foldCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldFoldX elVar ] (valueContext ctx)
    resFold = translateValue translate foldCtx resPred.nextId foldAbs.body
  in
    { stmts:
        [ PhpAssign accVar initExpr
        , PhpAssign srcVar srcExpr
        , normalizeIterableStmt srcVar
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ( [ PhpAssign elVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                <> resPred.stmts
                <>
                  [ PhpIf resPred.expr (resFold.stmts <> [ PhpAssign accVar resFold.expr ]) []
                  , incStmt iVar
                  ]
            )
        ]
    , accVar
    , nextId: resFold.nextId
    }
