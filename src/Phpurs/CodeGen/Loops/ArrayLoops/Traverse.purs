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
  ( ConstMonoidOp(..)
  , TravTarget
  , TraverseKind(..)
  , dynamicDispatch
  , lowerConstMonoidArray
  , lowerIdentityArray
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
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

type TravLoopVars =
  { baseId :: Int
  , srcVar :: String
  , lenVar :: String
  , iVar :: String
  , target :: TravTarget
  }

-- | Recognize the `(apply, map, pure)` triple passed to `traverseArrayImpl` for
-- | `Maybe`, `Either`, `Identity`, or strictly associative `Const`/`Forget` monoids.
matchTraverseKind :: TcoExpr -> TcoExpr -> TcoExpr -> Maybe TraverseKind
matchTraverseKind applyE mapE pureE
  | isQualified "Data.Maybe" "Just" pureE && isMaybeApply applyE && isMaybeMap mapE =
      Just TravMaybe
  | isQualified "Data.Either" "Right" pureE && isEitherApply applyE && isEitherMap mapE =
      Just TravEither
  | isIdentityApply applyE && isIdentityMap mapE && isIdentityPure pureE =
      Just TravIdentity
  | isConstMap mapE
  , Just op <- matchConstMonoid applyE pureE =
      Just (TravConstMonoid op)
  | otherwise = Nothing

isIdentityFn1 :: TcoExpr -> Boolean
isIdentityFn1 e = case matchOneArgAbs e of
  Just { pLvl, body } -> isLocalTco pLvl body
  Nothing -> false

isApplyFn2 :: TcoExpr -> Boolean
isApplyFn2 e = case matchTwoArgAbs e of
  Just { p1Lvl, p2Lvl, body } -> case flattenAnyCall body of
    Tuple f [ a ] -> isLocalTco p1Lvl f && isLocalTco p2Lvl a
    _ -> false
  Nothing -> false

isIdentityApply :: TcoExpr -> Boolean
isIdentityApply e = case peelTco e of
  Accessor d (GetProp "apply") | isQualified "Data.Identity" "applyIdentity" d -> true
  _ -> isIdentityFn1 e || isApplyFn2 e

isIdentityMap :: TcoExpr -> Boolean
isIdentityMap e = case peelTco e of
  Accessor d (GetProp "map") | isQualified "Data.Identity" "functorIdentity" d -> true
  _ -> isIdentityFn1 e || isApplyFn2 e

isIdentityPure :: TcoExpr -> Boolean
isIdentityPure e = case peelTco e of
  Accessor d (GetProp "pure") | isQualified "Data.Identity" "applicativeIdentity" d -> true
  _ -> isIdentityFn1 e || isQualified "Data.Identity" "Identity" e

isConstMap :: TcoExpr -> Boolean
isConstMap e = case peelTco e of
  Accessor d (GetProp "map") | isQualified "Data.Const" "functorConst" d -> true
  _ -> case matchTwoArgAbs e of
    Just { p2Lvl, body } -> isLocalTco p2Lvl body
    Nothing -> false

matchConstMonoid :: TcoExpr -> TcoExpr -> Maybe ConstMonoidOp
matchConstMonoid applyE pureE = do
  { body: memptyBody } <- matchOneArgAbs pureE
  { p1Lvl, p2Lvl, body: appBody } <- matchTwoArgAbs applyE
  case peelTco appBody, peelTco memptyBody of
    PrimOp (Op2 op lhs rhs), Lit lit
      | isLocalTco p1Lvl lhs && isLocalTco p2Lvl rhs -> case op, lit of
          OpIntNum OpAdd, LitInt 0 -> Just MonoidIntAdd
          OpIntNum OpMultiply, LitInt 1 -> Just MonoidIntMul
          OpStringAppend, LitString "" -> Just MonoidStringAppend
          OpBooleanAnd, LitBoolean true -> Just MonoidBoolAnd
          OpBooleanOr, LitBoolean false -> Just MonoidBoolOr
          _, _ -> Nothing
    _, _ -> Nothing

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
wrapOk _ v = v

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
lowerTraverseArray translate ctx nextId kind fn xs = case kind of
  TravIdentity -> lowerIdentityArray translate ctx nextId fn xs
  TravConstMonoid op -> lowerConstMonoidArray translate ctx nextId op fn xs
  _ -> lowerTraverseShortCircuit translate ctx nextId kind fn xs

lowerTraverseShortCircuit
  :: Translate
  -> TranslationContext
  -> Int
  -> TraverseKind
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerTraverseShortCircuit translate ctx nextId kind fn xs =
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
