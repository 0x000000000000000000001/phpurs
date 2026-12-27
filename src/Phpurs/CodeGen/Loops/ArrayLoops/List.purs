-- | Direct PHP lowering for `Data.Enum.enumFromTo` (arrays and lists) and
-- | single-pass `Data.List` `map`/`filter` loops (with `map <<< filter` fusion).
module Phpurs.CodeGen.Loops.ArrayLoops.List
  ( isListFoldr
  , lowerEnumFromToIntArray
  , lowerEnumFromToIntList
  , lowerFromFoldableList
  , lowerListFilter
  , lowerListMap
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( appendConsNode
  , consClass
  , matchCall1
  , matchCall2
  , nilInstance
  )
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , bindLoopVar
  , decStmt
  , flattenAnyCall
  , incStmt
  , isCtor0
  , isCtor2
  , isCtorField0
  , isCtorTag
  , isLocalTco
  , isQualified
  , matchOneArgAbs
  , matchTwoArgAbs
  , peelTco
  , pushStmt
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))

-- | Lower `Data.Enum.enumFromTo enumInt unfoldable1Array lo hi` to PHP `\range`,
-- | which natively handles both ascending (`lo <= hi`) and descending ranges.
lowerEnumFromToIntArray
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerEnumFromToIntArray translate ctx nextId lo hi =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
  in
    { stmts: resLo.stmts <> resHi.stmts
    , expr: PhpNamedCall "\\range" [ resLo.expr, resHi.expr ]
    , nextId: resHi.nextId
    }

-- | Lower `Data.Enum.enumFromTo enumInt unfoldable1List lo hi` by building
-- | `Cons` cells backwards from `hi` toward `lo` in one pass with zero reversal
-- | or dummy sentinel allocation.
lowerEnumFromToIntList
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerEnumFromToIntList translate ctx nextId lo hi =
  let
    resLo = translateValue translate ctx nextId lo
    resHi = translateValue translate ctx resLo.nextId hi
    baseId = resHi.nextId
    loVar = "__ef_lo_" <> show baseId
    hiVar = "__ef_hi_" <> show baseId
    curVar = "__ef_cur_" <> show baseId
    accVar = "__ef_acc_" <> show baseId
  in
    { stmts:
        resLo.stmts <> resHi.stmts <>
          [ PhpAssign loVar resLo.expr
          , PhpAssign hiVar resHi.expr
          , PhpAssign accVar nilInstance
          , PhpIf (PhpBinOp "<=" (PhpVar loVar) (PhpVar hiVar))
              [ PhpAssign curVar (PhpVar hiVar)
              , PhpWhile (PhpBinOp ">=" (PhpVar curVar) (PhpVar loVar))
                  [ PhpAssign accVar (PhpNew consClass [ PhpVar curVar, PhpVar accVar ])
                  , decStmt curVar
                  ]
              ]
              [ PhpAssign curVar (PhpVar hiVar)
              , PhpWhile (PhpBinOp "<=" (PhpVar curVar) (PhpVar loVar))
                  [ PhpAssign accVar (PhpNew consClass [ PhpVar curVar, PhpVar accVar ])
                  , incStmt curVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }

-- | Lower `Data.List.Types.listMap` in a single forward pass using a dummy
-- | sentinel `Cons(null, Nil)`, fusing `listMap <<< filter` when adjacent.
lowerListMap
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListMap translate ctx nextId mapAbs xs =
  case matchCall2 "Data.List" "filter" xs of
    Just { a: predFn, b: innerXs } | Just predAbs <- matchOneArgAbs predFn ->
      lowerListMapFilter translate ctx nextId mapAbs predAbs innerXs
    _ ->
      lowerListMapPlain translate ctx nextId mapAbs xs

lowerListMapFilter
  :: Translate
  -> TranslationContext
  -> Int
  -> OneArgAbs
  -> OneArgAbs
  -> TcoExpr
  -> TranslationResult
lowerListMapFilter translate ctx nextId mapAbs predAbs innerXs =
  let
    resXs = translateValue translate ctx nextId innerXs
    baseId = resXs.nextId
    curVar = "__ll_cur_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    elVar = "__ll_el_" <> show baseId
    predCtx = bindLoopVar (localId predAbs.pId predAbs.pLvl) elVar (valueContext ctx)
    resPred = translateValue translate predCtx (baseId + 1) predAbs.body
    mapCtx = bindLoopVar (localId mapAbs.pId mapAbs.pLvl) elVar (valueContext ctx)
    resMap = translateValue translate mapCtx resPred.nextId mapAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign curVar resXs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign elVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resPred.stmts
                  <>
                    [ PhpIf resPred.expr
                        (resMap.stmts <> appendConsNode nodeVar tailVar resMap.expr)
                        []
                    , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                    ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resMap.nextId
    }

lowerListMapPlain
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListMapPlain translate ctx nextId mapAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    curVar = "__ll_cur_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    oldX = localId mapAbs.pId mapAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    resBody = translateValue translate bodyCtx (baseId + 2) mapAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign curVar resXs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resBody.stmts
                  <> appendConsNode nodeVar tailVar resBody.expr
                  <> [ PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1") ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resBody.nextId
    }

-- | Lower `Data.List.filter` in a single forward pass using a dummy sentinel.
lowerListFilter
  :: Translate -> TranslationContext -> Int -> OneArgAbs -> TcoExpr -> TranslationResult
lowerListFilter translate ctx nextId predAbs xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    curVar = "__ll_cur_" <> show baseId
    headVar = "__ll_head_" <> show baseId
    tailVar = "__ll_tail_" <> show baseId
    nodeVar = "__ll_node_" <> show baseId
    oldX = localId predAbs.pId predAbs.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    resCond = translateValue translate bodyCtx (baseId + 2) predAbs.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign curVar resXs.expr
          , PhpAssign headVar (PhpNew consClass [ PhpNull, nilInstance ])
          , PhpAssign tailVar (PhpVar headVar)
          , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
              ( [ PhpAssign xVar (PhpPropertyAccess (PhpVar curVar) "value0") ]
                  <> resCond.stmts
                  <>
                    [ PhpIf resCond.expr
                        (appendConsNode nodeVar tailVar (PhpVar xVar))
                        []
                    , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
                    ]
              )
          ]
    , expr: PhpPropertyAccess (PhpVar headVar) "value1"
    , nextId: resCond.nextId
    }

-- | Recognize `Data.List.Types.foldableList.foldr` in both un-inlined
-- | (`foldableList.foldr`) and PBO-inlined (`foldl (flip f) b <<< rev`) forms.
isListFoldr :: TcoExpr -> Boolean
isListFoldr expr = case peelTco expr of
  Accessor dict (GetProp "foldr") | isQualified "Data.List.Types" "foldableList" dict -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl: fLvl, p2Lvl: bLvl, body } -> case peelTco body of
      LetRec goLvl binds compBody -> case NEA.toArray binds of
        [ Tuple _ goVal ] ->
          isListRevWorker goLvl goVal && isFoldlFlipCompose fLvl bLvl (Just goLvl) compBody
        _ -> false
      _ -> isFoldlFlipCompose fLvl bLvl Nothing body
    Nothing -> false

isListRevWorker :: Level -> TcoExpr -> Boolean
isListRevWorker goLvl goVal = case matchTwoArgAbs goVal of
  Just { p1Lvl: accLvl, p2Lvl: xsLvl, body } -> case peelTco body of
    Branch pairs _ -> case NEA.toArray pairs of
      [ Pair c1 b1, Pair c2 b2 ] ->
        checkArms accLvl xsLvl c1 b1 c2 b2 || checkArms accLvl xsLvl c2 b2 c1 b1
      _ -> false
    _ -> false
  Nothing -> false
  where
  checkArms accLvl xsLvl cCons bCons cNil bNil =
    isCtorTag "Data.List.Types" "Cons" xsLvl cCons
      && isCtorTag "Data.List.Types" "Nil" xsLvl cNil
      && isLocalTco accLvl bNil
      && case flattenAnyCall bCons of
        Tuple head [ newAcc, restXs ] | isLocalTco goLvl head ->
          case isCtor2 "Data.List.Types" "Cons" newAcc of
            Just { fst, snd } ->
              isCtorField0 "Data.List.Types" "Cons" xsLvl fst
                && isLocalTco accLvl snd
                && isConsField1 xsLvl restXs
            Nothing -> false
        _ -> false

isConsField1 :: Level -> TcoExpr -> Boolean
isConsField1 targetLvl expr = case peelTco expr of
  Accessor arg
    (GetCtorField (Qualified (Just (ModuleName "Data.List.Types")) (Ident "Cons")) _ _ _ _ 1) ->
    isLocalTco targetLvl arg
  _ -> false

isFoldlFlipCompose :: Level -> Level -> Maybe Level -> TcoExpr -> Boolean
isFoldlFlipCompose fLvl bLvl mbGoLvl expr =
  case matchCall2 "Control.Semigroupoid" "composeImpl" expr of
    Just { a: fPart, b: gPart } ->
      isFoldlFlipCall fLvl bLvl fPart && case mbGoLvl of
        Just goLvl -> isGoNilCall goLvl gPart
        Nothing -> case peelTco gPart of
          LetRec goLvl binds callBody -> case NEA.toArray binds of
            [ Tuple _ goVal ] -> isListRevWorker goLvl goVal && isGoNilCall goLvl callBody
            _ -> false
          _ -> isQualified "Data.List" "reverse" gPart
    Nothing -> false

isFoldlFlipCall :: Level -> Level -> TcoExpr -> Boolean
isFoldlFlipCall fLvl bLvl expr = case flattenAnyCall expr of
  Tuple head [ flipFn, initB ] | isLocalTco bLvl initB ->
    isFoldableListFoldl head && isFlippedCall fLvl flipFn
  Tuple head [ dict, flipFn, initB ]
    | isQualified "Data.Foldable" "foldl" head
    , isQualified "Data.List.Types" "foldableList" dict
    , isLocalTco bLvl initB ->
        isFlippedCall fLvl flipFn
  _ -> false

isFoldableListFoldl :: TcoExpr -> Boolean
isFoldableListFoldl expr = case peelTco expr of
  Accessor dict (GetProp "foldl") -> isQualified "Data.List.Types" "foldableList" dict
  _ -> case flattenAnyCall expr of
    Tuple head [ dict ] ->
      isQualified "Data.Foldable" "foldl" head
        && isQualified "Data.List.Types" "foldableList" dict
    _ -> false

isFlippedCall :: Level -> TcoExpr -> Boolean
isFlippedCall fLvl expr = case matchTwoArgAbs expr of
  Just { p1Lvl: bArg, p2Lvl: aArg, body } -> case flattenAnyCall body of
    Tuple head [ aRef, bRef ] ->
      isLocalTco fLvl head && isLocalTco aArg aRef && isLocalTco bArg bRef
    _ -> false
  Nothing -> false

isGoNilCall :: Level -> TcoExpr -> Boolean
isGoNilCall goLvl expr = case flattenAnyCall expr of
  Tuple head [ nilArg ] ->
    isLocalTco goLvl head && isCtor0 "Data.List.Types" "Nil" nilArg
  _ -> false

-- | Lower `Data.Array.fromFoldableImpl foldableList.foldr xs` directly to a
-- | flat `while ($cur instanceof Cons)` array push loop, fusing
-- | `Data.List.reverse` into `\array_reverse` without allocating a reversed list.
lowerFromFoldableList :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerFromFoldableList translate ctx nextId xs =
  let
    Tuple reversed srcExpr = case matchCall1 "Data.List" "reverse" xs of
      Just inner -> Tuple true inner
      Nothing -> Tuple false xs
    resSrc = translateValue translate ctx nextId srcExpr
    baseId = resSrc.nextId
    curVar = "__la_cur_" <> show baseId
    outVar = "__la_out_" <> show baseId
    loopStmts =
      [ PhpAssign curVar resSrc.expr
      , PhpAssign outVar (PhpArray [])
      , PhpWhile (PhpInstanceOf (PhpVar curVar) consClass)
          [ pushStmt outVar (PhpPropertyAccess (PhpVar curVar) "value0")
          , PhpAssign curVar (PhpPropertyAccess (PhpVar curVar) "value1")
          ]
      ]
  in
    { stmts: resSrc.stmts <> loopStmts
    , expr: if reversed then PhpNamedCall "\\array_reverse" [ PhpVar outVar ] else PhpVar outVar
    , nextId: baseId + 1
    }
