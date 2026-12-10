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
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep (TraverseKind) as TraverseStepReexport
import Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep
  ( TravTarget
  , TraverseKind(..)
  , dynamicDispatch
  , translateTravStep
  )
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , bindLoopVar
  , flattenAnyCall
  , incStmt
  , isCtor0
  , isCtor1
  , isCtorField0
  , isCtorTag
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
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))

type TravLoopVars =
  { baseId :: Int
  , srcVar :: String
  , lenVar :: String
  , iVar :: String
  , target :: TravTarget
  }

-- | Recognize the `(apply, map, pure)` triple passed to `traverseArrayImpl` for
-- | `Maybe` or `Either`, including PBO-inlined `functor*`/`apply*` lambdas.
matchTraverseKind :: TcoExpr -> TcoExpr -> TcoExpr -> Maybe TraverseKind
matchTraverseKind applyE mapE pureE
  | isQualified "Data.Maybe" "Just" pureE && isMaybeApply applyE && isMaybeMap mapE =
      Just TravMaybe
  | isQualified "Data.Either" "Right" pureE && isEitherApply applyE && isEitherMap mapE =
      Just TravEither
  | otherwise = Nothing

isNothingExpr :: Level -> TcoExpr -> Boolean
isNothingExpr lvl e = isCtor0 "Data.Maybe" "Nothing" e || isLocalTco lvl e

isCtor1AppOf
  :: String -> String -> (TcoExpr -> Boolean) -> (TcoExpr -> Boolean) -> TcoExpr -> Boolean
isCtor1AppOf mn cn isFn isArg e = case isCtor1 mn cn e of
  Just inner -> case flattenAnyCall inner of
    Tuple f [ a ] -> isFn f && isArg a
    _ -> false
  Nothing -> false

matchEitherOrder
  :: (TcoExpr -> Boolean)
  -> (TcoExpr -> Boolean)
  -> (TcoExpr -> Boolean)
  -> (TcoExpr -> Boolean)
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> Boolean
matchEitherOrder pA1 pB1 pA2 pB2 c1 b1 c2 b2 =
  (pA1 c1 && pB1 b1 && pA2 c2 && pB2 b2) || (pA2 c1 && pB2 b1 && pA1 c2 && pB1 b2)

isMaybeMap :: TcoExpr -> Boolean
isMaybeMap expr = case peelTco expr of
  Accessor d (GetProp "map") | isQualified "Data.Maybe" "functorMaybe" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } -> case peelTco body of
      Branch pairs def ->
        let
          isJustBody = isCtor1AppOf "Data.Maybe" "Just" (isLocalTco p1Lvl)
            (isCtorField0 "Data.Maybe" "Just" p2Lvl)
        in
          case NEA.toArray pairs of
            [ Pair c1 b1 ] ->
              isCtorTag "Data.Maybe" "Just" p2Lvl c1
                && isJustBody b1
                && isNothingExpr p2Lvl def
            [ Pair c1 b1, Pair c2 b2 ] ->
              matchEitherOrder
                (isCtorTag "Data.Maybe" "Just" p2Lvl)
                isJustBody
                (isCtorTag "Data.Maybe" "Nothing" p2Lvl)
                (isNothingExpr p2Lvl)
                c1
                b1
                c2
                b2
            _ -> false
      _ -> false
    Nothing -> false

isMaybeApply :: TcoExpr -> Boolean
isMaybeApply expr = case peelTco expr of
  Accessor d (GetProp "apply") | isQualified "Data.Maybe" "applyMaybe" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } -> case peelTco body of
      Branch pairs def -> case NEA.toArray pairs of
        [ Pair c1 b1, Pair c2 b2 ] ->
          matchEitherOrder
            (isCtorTag "Data.Maybe" "Just" p1Lvl)
            (isMaybeApplyInner p1Lvl p2Lvl)
            (isCtorTag "Data.Maybe" "Nothing" p1Lvl)
            (isNothingExpr p1Lvl)
            c1
            b1
            c2
            b2
        [ Pair c1 b1 ] ->
          isCtorTag "Data.Maybe" "Just" p1Lvl c1
            && isMaybeApplyInner p1Lvl p2Lvl b1
            && isNothingExpr p1Lvl def
        _ -> false
      _ -> false
    Nothing -> false

isMaybeApplyInner :: Level -> Level -> TcoExpr -> Boolean
isMaybeApplyInner fLvl xLvl body = case peelTco body of
  Branch pairs def -> case NEA.toArray pairs of
    [ Pair c1 b1 ] ->
      isCtorTag "Data.Maybe" "Just" xLvl c1
        && isCtor1AppOf "Data.Maybe" "Just"
          (isCtorField0 "Data.Maybe" "Just" fLvl)
          (isCtorField0 "Data.Maybe" "Just" xLvl)
          b1
        && isNothingExpr xLvl def
    _ -> false
  _ -> false

isLeftPass :: Level -> TcoExpr -> Boolean
isLeftPass lvl e =
  isLocalTco lvl e
    || case isCtor1 "Data.Either" "Left" e of
      Just inner -> isCtorField0 "Data.Either" "Left" lvl inner
      Nothing -> false

matchEitherBranch :: Level -> (TcoExpr -> Boolean) -> TcoExpr -> Boolean
matchEitherBranch scrutLvl isRightBody body = case peelTco body of
  Branch pairs _ -> case NEA.toArray pairs of
    [ Pair c1 b1, Pair c2 b2 ] ->
      matchEitherOrder
        (isCtorTag "Data.Either" "Left" scrutLvl)
        (isLeftPass scrutLvl)
        (isCtorTag "Data.Either" "Right" scrutLvl)
        isRightBody
        c1
        b1
        c2
        b2
    _ -> false
  _ -> false

isEitherMap :: TcoExpr -> Boolean
isEitherMap expr = case peelTco expr of
  Accessor d (GetProp "map") | isQualified "Data.Either" "functorEither" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } ->
      matchEitherBranch p2Lvl
        ( isCtor1AppOf "Data.Either" "Right" (isLocalTco p1Lvl)
            (isCtorField0 "Data.Either" "Right" p2Lvl)
        )
        body
    Nothing -> false

isEitherApply :: TcoExpr -> Boolean
isEitherApply expr = case peelTco expr of
  Accessor d (GetProp "apply") | isQualified "Data.Either" "applyEither" d -> true
  _ -> case matchTwoArgAbs expr of
    Just { p1Lvl, p2Lvl, body } ->
      matchEitherBranch p1Lvl
        ( matchEitherBranch p2Lvl
            ( isCtor1AppOf "Data.Either" "Right"
                (isCtorField0 "Data.Either" "Right" p1Lvl)
                (isCtorField0 "Data.Either" "Right" p2Lvl)
            )
        )
        body
    Nothing -> false

wrapOk :: TraverseKind -> PhpExpr -> PhpExpr
wrapOk TravMaybe v = PhpNew justClass [ v ]
wrapOk TravEither v = PhpNew rightClass [ v ]

-- | Lower `Data.Traversable.traverseArrayImpl` over `Maybe` or `Either` into a
-- | flat short-circuiting `while` loop.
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
    vars =
      { baseId
      , srcVar: "__tr_src_" <> show baseId
      , lenVar: "__tr_len_" <> show baseId
      , iVar: "__tr_i_" <> show baseId
      , target:
          { kind
          , outVar: "__tr_out_" <> show baseId
          , resVar: "__tr_res_" <> show baseId
          , nextLabel: "tr_next_" <> show baseId
          , doneLabel: "tr_done_" <> show baseId
          }
      }
  in
    case matchOneArgAbs fn of
      Just abs1 -> lowerTraverseInline translate ctx vars resXs abs1
      Nothing -> lowerTraverseDynamic translate ctx vars resXs fn

lowerTraverseInline
  :: Translate
  -> TranslationContext
  -> TravLoopVars
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
lowerTraverseInline translate ctx vars resXs abs1 =
  let
    oldX = localId abs1.pId abs1.pLvl
    xVar = oldX <> "_" <> show (vars.baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    stepRes = translateTravStep translate bodyCtx vars.target (vars.baseId + 2) abs1.body
  in
    { stmts:
        resXs.stmts <>
          [ PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.target.outVar (PhpArray [])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpAssign vars.target.resVar PhpNull
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar)) ]
                  <> stepRes.stmts
                  <> [ PhpLabel vars.target.nextLabel, incStmt vars.iVar ]
              )
          , PhpAssign vars.target.resVar (wrapOk vars.target.kind (PhpVar vars.target.outVar))
          , PhpLabel vars.target.doneLabel
          ]
    , expr: PhpVar vars.target.resVar
    , nextId: stepRes.nextId
    }

lowerTraverseDynamic
  :: Translate
  -> TranslationContext
  -> TravLoopVars
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
lowerTraverseDynamic translate ctx vars resXs fn =
  let
    resFn = translateValue translate ctx (vars.baseId + 1) fn
    fnVar = "__tr_fn_" <> show resFn.nextId
    rVar = "__tr_r_" <> show resFn.nextId
    dispatch = dynamicDispatch vars.target rVar
  in
    { stmts:
        resXs.stmts <> resFn.stmts <>
          [ PhpAssign fnVar resFn.expr
          , PhpAssign vars.srcVar resXs.expr
          , PhpAssign vars.lenVar (PhpNamedCall "\\count" [ PhpVar vars.srcVar ])
          , PhpAssign vars.target.outVar (PhpArray [])
          , PhpAssign vars.iVar (PhpInt 0)
          , PhpAssign vars.target.resVar PhpNull
          , PhpWhile (PhpBinOp "<" (PhpVar vars.iVar) (PhpVar vars.lenVar))
              ( [ PhpAssign rVar
                    ( PhpCall (PhpVar fnVar)
                        [ PhpArrayIndex (PhpVar vars.srcVar) (PhpVar vars.iVar) ]
                    )
                ]
                  <> dispatch
                  <> [ incStmt vars.iVar ]
              )
          , PhpAssign vars.target.resVar (wrapOk vars.target.kind (PhpVar vars.target.outVar))
          , PhpLabel vars.target.doneLabel
          ]
    , expr: PhpVar vars.target.resVar
    , nextId: resFn.nextId + 1
    }
