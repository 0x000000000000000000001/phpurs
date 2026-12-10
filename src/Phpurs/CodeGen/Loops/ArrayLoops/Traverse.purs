-- | Direct PHP `while` loop lowering and deforestation for
-- | `Data.Traversable.traverseArrayImpl` over `Maybe` and `Either` applicatives,
-- | eliminating applicative closures, per-element `Just`/`Right` boxes, and
-- | short-circuiting immediately on the first `Nothing`/`Left`.
module Phpurs.CodeGen.Loops.ArrayLoops.Traverse
  ( module TraverseStepReexport
  , lowerTraverseArray
  , matchTraverseKind
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (incStmt)
import Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep (TraverseKind(..)) as TraverseStepReexport
import Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep
  ( TravTarget
  , TraverseKind(..)
  , dynamicDispatch
  , isCtor1
  , translateTravStep
  )
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , flattenAnyCall
  , isLocalTco
  , isQualified
  , justClass
  , matchOneArgAbs
  , matchTwoArgAbs
  , peelTco
  , rightClass
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

matchTraverseKind :: TcoExpr -> TcoExpr -> TcoExpr -> Maybe TraverseKind
matchTraverseKind applyE mapE pureE
  | isQualified "Data.Maybe" "Just" pureE && isMaybeApply applyE && isMaybeMap mapE =
      Just TravMaybe
  | isQualified "Data.Either" "Right" pureE && isEitherApply applyE && isEitherMap mapE =
      Just TravEither
  | otherwise = Nothing

isTag :: String -> String -> Level -> TcoExpr -> Boolean
isTag mn cn lvl e = case peelTco e of
  PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName m)) (Ident i))) arg) ->
    m == mn && i == cn && isLocalTco lvl arg
  _ -> false

isField0 :: String -> String -> Level -> TcoExpr -> Boolean
isField0 mn cn lvl e = case peelTco e of
  Accessor arg (GetCtorField (Qualified (Just (ModuleName m)) (Ident i)) _ _ _ _ 0) ->
    m == mn && i == cn && isLocalTco lvl arg
  _ -> false

isNothingExpr :: Level -> TcoExpr -> Boolean
isNothingExpr lvl e = case peelTco e of
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
  _ -> isQualified "Data.Maybe" "Nothing" e || isLocalTco lvl e

isMaybeMap :: TcoExpr -> Boolean
isMaybeMap expr = case peelTco expr of
  Accessor d (GetProp "map") | isQualified "Data.Maybe" "functorMaybe" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } -> case peelTco body of
      Branch pairs def -> case NEA.toArray pairs of
        [ Pair c1 b1 ] ->
          isTag "Data.Maybe" "Just" p2Lvl c1
            && isJustAppOf (isLocalTco p1Lvl) (isField0 "Data.Maybe" "Just" p2Lvl) b1
            && isNothingExpr p2Lvl def
        [ Pair c1 b1, Pair c2 b2 ] ->
          ( isTag "Data.Maybe" "Just" p2Lvl c1
              && isJustAppOf (isLocalTco p1Lvl) (isField0 "Data.Maybe" "Just" p2Lvl) b1
              && isTag "Data.Maybe" "Nothing" p2Lvl c2
              && isNothingExpr p2Lvl b2
          )
            ||
              ( isTag "Data.Maybe" "Nothing" p2Lvl c1
                  && isNothingExpr p2Lvl b1
                  && isTag "Data.Maybe" "Just" p2Lvl c2
                  && isJustAppOf (isLocalTco p1Lvl) (isField0 "Data.Maybe" "Just" p2Lvl) b2
              )
        _ -> false
      _ -> false
    Nothing -> false

isJustAppOf :: (TcoExpr -> Boolean) -> (TcoExpr -> Boolean) -> TcoExpr -> Boolean
isJustAppOf isFn isArg e = case isCtor1 "Data.Maybe" "Just" e of
  Just inner -> case flattenAnyCall inner of
    Tuple f [ a ] -> isFn f && isArg a
    _ -> false
  Nothing -> false

isMaybeApply :: TcoExpr -> Boolean
isMaybeApply expr = case peelTco expr of
  Accessor d (GetProp "apply") | isQualified "Data.Maybe" "applyMaybe" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } -> case peelTco body of
      Branch pairs _ -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ] ->
          ( isTag "Data.Maybe" "Just" p1Lvl c1
              && isMaybeApplyInner p1Lvl p2Lvl b1
              && isTag "Data.Maybe" "Nothing" p1Lvl c2
              && isNothingExpr p1Lvl b2
          )
            ||
              ( isTag "Data.Maybe" "Nothing" p1Lvl c1
                  && isNothingExpr p1Lvl b1
                  && isTag "Data.Maybe" "Just" p1Lvl c2
                  && isMaybeApplyInner p1Lvl p2Lvl b2
              )
        [ Pair c1 b1 ] ->
          isTag "Data.Maybe" "Just" p1Lvl c1 && isMaybeApplyInner p1Lvl p2Lvl b1
        _ -> false
      _ -> false
    Nothing -> false

isMaybeApplyInner :: Level -> Level -> TcoExpr -> Boolean
isMaybeApplyInner fLvl xLvl body = case peelTco body of
  Branch pairs def -> case NEA.toArray pairs of
    [ Pair c1 b1 ] ->
      isTag "Data.Maybe" "Just" xLvl c1
        && isJustAppOf (isField0 "Data.Maybe" "Just" fLvl) (isField0 "Data.Maybe" "Just" xLvl) b1
        && isNothingExpr xLvl def
    _ -> false
  _ -> false

isRightAppOf :: (TcoExpr -> Boolean) -> (TcoExpr -> Boolean) -> TcoExpr -> Boolean
isRightAppOf isFn isArg e = case isCtor1 "Data.Either" "Right" e of
  Just inner -> case flattenAnyCall inner of
    Tuple f [ a ] -> isFn f && isArg a
    _ -> false
  Nothing -> false

isLeftPass :: Level -> TcoExpr -> Boolean
isLeftPass lvl e =
  isLocalTco lvl e
    || case isCtor1 "Data.Either" "Left" e of
      Just inner -> isField0 "Data.Either" "Left" lvl inner
      Nothing -> false

isEitherMap :: TcoExpr -> Boolean
isEitherMap expr = case peelTco expr of
  Accessor d (GetProp "map") | isQualified "Data.Either" "functorEither" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } -> case peelTco body of
      Branch pairs _ -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ] ->
          ( isTag "Data.Either" "Left" p2Lvl c1 && isLeftPass p2Lvl b1
              && isTag "Data.Either" "Right" p2Lvl c2
              && isRightAppOf (isLocalTco p1Lvl) (isField0 "Data.Either" "Right" p2Lvl) b2
          )
            ||
              ( isTag "Data.Either" "Right" p2Lvl c1
                  && isRightAppOf (isLocalTco p1Lvl) (isField0 "Data.Either" "Right" p2Lvl) b1
                  && isTag "Data.Either" "Left" p2Lvl c2
                  && isLeftPass p2Lvl b2
              )
        _ -> false
      _ -> false
    Nothing -> false

isEitherApply :: TcoExpr -> Boolean
isEitherApply expr = case peelTco expr of
  Accessor d (GetProp "apply") | isQualified "Data.Either" "applyEither" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } -> case peelTco body of
      Branch pairs _ -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ] ->
          ( isTag "Data.Either" "Left" p1Lvl c1 && isLeftPass p1Lvl b1
              && isTag "Data.Either" "Right" p1Lvl c2
              && isEitherApplyInner p1Lvl p2Lvl b2
          )
            ||
              ( isTag "Data.Either" "Right" p1Lvl c1
                  && isEitherApplyInner p1Lvl p2Lvl b1
                  && isTag "Data.Either" "Left" p1Lvl c2
                  && isLeftPass p1Lvl b2
              )
        _ -> false
      _ -> false
    Nothing -> false

isEitherApplyInner :: Level -> Level -> TcoExpr -> Boolean
isEitherApplyInner fLvl xLvl body = case peelTco body of
  Branch pairs _ -> case NEA.toArray pairs of
    [ Pair c1 b1, Pair c2 b2 ] ->
      ( isTag "Data.Either" "Left" xLvl c1 && isLeftPass xLvl b1
          && isTag "Data.Either" "Right" xLvl c2
          && isRightAppOf (isField0 "Data.Either" "Right" fLvl)
            (isField0 "Data.Either" "Right" xLvl)
            b2
      )
        ||
          ( isTag "Data.Either" "Right" xLvl c1
              && isRightAppOf (isField0 "Data.Either" "Right" fLvl)
                (isField0 "Data.Either" "Right" xLvl)
                b1
              && isTag "Data.Either" "Left" xLvl c2
              && isLeftPass xLvl b2
          )
    _ -> false
  _ -> false

wrapOk :: TraverseKind -> PhpExpr -> PhpExpr
wrapOk TravMaybe v = PhpNew justClass [ v ]
wrapOk TravEither v = PhpNew rightClass [ v ]

lowerTraverseArray
  :: Translate
  -> TranslationContext
  -> Int
  -> TraverseKind
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerTraverseArray translate ctx nextId kind fn xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__tr_src_" <> show baseId
    lenVar = "__tr_len_" <> show baseId
    iVar = "__tr_i_" <> show baseId
    target =
      { kind
      , outVar: "__tr_out_" <> show baseId
      , resVar: "__tr_res_" <> show baseId
      , nextLabel: "tr_next_" <> show baseId
      , doneLabel: "tr_done_" <> show baseId
      }
  in
    case matchOneArgAbs fn of
      Just abs1 -> lowerTraverseInline translate ctx target baseId srcVar lenVar iVar resXs abs1
      Nothing -> lowerTraverseDynamic translate ctx target baseId srcVar lenVar iVar resXs fn

lowerTraverseInline
  :: Translate
  -> TranslationContext
  -> TravTarget
  -> Int
  -> String
  -> String
  -> String
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
lowerTraverseInline translate ctx target baseId srcVar lenVar iVar resXs abs1 =
  let
    oldX = localId abs1.pId abs1.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = (valueContext ctx)
      { boundVars = Map.insert oldX xVar ctx.boundVars
      , scalarRecordVars = Map.delete oldX ctx.scalarRecordVars
      }
    stepRes = translateTravStep translate bodyCtx target (baseId + 2) abs1.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign target.outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpAssign target.resVar PhpNull
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> stepRes.stmts
                  <> [ PhpLabel target.nextLabel, incStmt iVar ]
              )
          , PhpAssign target.resVar (wrapOk target.kind (PhpVar target.outVar))
          , PhpLabel target.doneLabel
          ]
    , expr: PhpVar target.resVar
    , nextId: stepRes.nextId
    }

lowerTraverseDynamic
  :: Translate
  -> TranslationContext
  -> TravTarget
  -> Int
  -> String
  -> String
  -> String
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
lowerTraverseDynamic translate ctx target baseId srcVar lenVar iVar resXs fn =
  let
    resFn = translateValue translate ctx (baseId + 1) fn
    fnVar = "__tr_fn_" <> show resFn.nextId
    rVar = "__tr_r_" <> show resFn.nextId
    dispatch = dynamicDispatch target rVar
  in
    { stmts:
        resXs.stmts <> resFn.stmts <>
          [ PhpAssign fnVar resFn.expr
          , PhpAssign srcVar resXs.expr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign target.outVar (PhpArray [])
          , PhpAssign iVar (PhpInt 0)
          , PhpAssign target.resVar PhpNull
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign rVar
                    (PhpCall (PhpVar fnVar) [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ])
                ]
                  <> dispatch
                  <> [ incStmt iVar ]
              )
          , PhpAssign target.resVar (wrapOk target.kind (PhpVar target.outVar))
          , PhpLabel target.doneLabel
          ]
    , expr: PhpVar target.resVar
    , nextId: resFn.nextId + 1
    }
