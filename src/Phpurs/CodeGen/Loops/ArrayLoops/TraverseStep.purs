-- | Step-body lowering and short-circuit dispatch for
-- | `Data.Traversable.traverseArrayImpl` over `Maybe` and `Either`.
module Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep
  ( ConstMonoidOp(..)
  , TravTarget
  , TraverseKind(..)
  , dynamicDispatch
  , lowerConstMonoidArray
  , lowerIdentityArray
  , translateTravStep
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , StepOut
  , bindLoopVar
  , incStmt
  , isCtor0
  , isCtor1
  , justClass
  , leftClass
  , matchOneArgAbs
  , nothingInstance
  , pushStmt
  , translatePureStep
  )
import Phpurs.CodeGen.Operators (translateOperator2)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendOperator2(..), BackendOperatorNum(..))

-- | Strictly associative monoid operations safe to left-fold instead of
-- | `traverseArrayImpl`'s balanced tree (excludes IEEE-754 float `+`/`*`).
data ConstMonoidOp
  = MonoidIntAdd
  | MonoidIntMul
  | MonoidStringAppend
  | MonoidBoolAnd
  | MonoidBoolOr

data TraverseKind
  = TravMaybe
  | TravEither
  | TravIdentity
  | TravConstMonoid ConstMonoidOp

type TravTarget =
  { kind :: TraverseKind
  , outVar :: String
  , resVar :: String
  , nextLabel :: String
  , doneLabel :: String
  }

-- | Emit runtime short-circuit check and push for a dynamic `Maybe`/`Either`
-- | element result stored in `$rVar`.
dynamicDispatch :: TravTarget -> String -> Array PhpExpr
dynamicDispatch target rVar = case target.kind of
  TravMaybe ->
    [ PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar rVar) justClass))
        [ PhpAssign target.resVar nothingInstance, PhpGoto target.doneLabel ]
        []
    , pushStmt target.outVar (PhpPropertyAccess (PhpVar rVar) "value0")
    ]
  TravEither ->
    [ PhpIf (PhpInstanceOf (PhpVar rVar) leftClass)
        [ PhpAssign target.resVar (PhpVar rVar), PhpGoto target.doneLabel ]
        []
    , pushStmt target.outVar (PhpPropertyAccess (PhpVar rVar) "value0")
    ]
  _ -> []

-- | Lower `traverseArrayImpl` over `Identity` into a flat `while` map loop,
-- | inlining `fn` directly when it is a lambda.
lowerIdentityArray
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerIdentityArray translate ctx nextId fn xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__tr_src_" <> show baseId
    lenVar = "__tr_len_" <> show baseId
    outVar = "__tr_out_" <> show baseId
    iVar = "__tr_i_" <> show baseId
    elemExpr = PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)
  in
    case matchOneArgAbs fn of
      Just abs1 ->
        let
          oldX = localId abs1.pId abs1.pLvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
          resBody = translateValue translate bodyCtx (baseId + 2) abs1.body
        in
          { stmts: resXs.stmts <>
              [ PhpAssign srcVar resXs.expr
              , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign outVar (PhpArray [])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  ( [ PhpAssign xVar elemExpr ] <> resBody.stmts
                      <> [ pushStmt outVar resBody.expr, incStmt iVar ]
                  )
              ]
          , expr: PhpVar outVar
          , nextId: resBody.nextId
          }
      Nothing ->
        let
          resFn = translateValue translate ctx (baseId + 1) fn
          fnVar = "__tr_fn_" <> show resFn.nextId
        in
          { stmts: resXs.stmts <> resFn.stmts <>
              [ PhpAssign fnVar resFn.expr
              , PhpAssign srcVar resXs.expr
              , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign outVar (PhpArray [])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  [ pushStmt outVar (PhpCall (PhpVar fnVar) [ elemExpr ]), incStmt iVar ]
              ]
          , expr: PhpVar outVar
          , nextId: resFn.nextId + 1
          }

constMonoidSpec
  :: ConstMonoidOp
  -> { mempty :: PhpExpr, combine :: PhpExpr -> PhpExpr -> PhpExpr, strictBool :: Boolean }
constMonoidSpec = case _ of
  MonoidIntAdd ->
    { mempty: PhpInt 0, combine: translateOperator2 (OpIntNum OpAdd), strictBool: false }
  MonoidIntMul ->
    { mempty: PhpInt 1, combine: translateOperator2 (OpIntNum OpMultiply), strictBool: false }
  MonoidStringAppend -> { mempty: PhpString "", combine: PhpBinOp ".", strictBool: false }
  MonoidBoolAnd -> { mempty: PhpBoolean true, combine: PhpBinOp "&&", strictBool: true }
  MonoidBoolOr -> { mempty: PhpBoolean false, combine: PhpBinOp "||", strictBool: true }

-- | Lower `traverseArrayImpl` over a strictly associative `Const m` / `Forget m`
-- | monoid into a zero-allocation `while` accumulation loop.
lowerConstMonoidArray
  :: Translate
  -> TranslationContext
  -> Int
  -> ConstMonoidOp
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerConstMonoidArray translate ctx nextId op fn xs =
  let
    resXs = translateValue translate ctx nextId xs
    baseId = resXs.nextId
    srcVar = "__tr_src_" <> show baseId
    lenVar = "__tr_len_" <> show baseId
    accVar = "__tr_acc_" <> show baseId
    iVar = "__tr_i_" <> show baseId
    elemExpr = PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)
    spec = constMonoidSpec op
  in
    case matchOneArgAbs fn of
      Just abs1 -> lowerConstInline translate ctx baseId srcVar lenVar accVar iVar elemExpr
        spec.mempty
        spec.combine
        spec.strictBool
        resXs
        abs1
      Nothing ->
        let
          resFn = translateValue translate ctx (baseId + 1) fn
          fnVar = "__tr_fn_" <> show resFn.nextId
          elVar = "__tr_el_" <> show (resFn.nextId + 1)
          callExpr = PhpCall (PhpVar fnVar) [ elemExpr ]
          stepStmts =
            if spec.strictBool then
              [ PhpAssign elVar callExpr
              , PhpAssign accVar (spec.combine (PhpVar accVar) (PhpVar elVar))
              ]
            else
              [ PhpAssign accVar (spec.combine (PhpVar accVar) callExpr) ]
        in
          { stmts: resXs.stmts <> resFn.stmts <>
              [ PhpAssign fnVar resFn.expr
              , PhpAssign srcVar resXs.expr
              , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign accVar spec.mempty
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  (stepStmts <> [ incStmt iVar ])
              ]
          , expr: PhpVar accVar
          , nextId: resFn.nextId + 2
          }

lowerConstInline
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> String
  -> String
  -> PhpExpr
  -> PhpExpr
  -> (PhpExpr -> PhpExpr -> PhpExpr)
  -> Boolean
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
lowerConstInline
  translate
  ctx
  baseId
  srcVar
  lenVar
  accVar
  iVar
  elemExpr
  memptyExpr
  combine
  strictBool
  resXs
  abs1 =
  let
    oldX = localId abs1.pId abs1.pLvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVar oldX xVar (valueContext ctx)
    resBody = translateValue translate bodyCtx (baseId + 2) abs1.body
    elVar = "__tr_el_" <> show resBody.nextId
    stepStmts =
      if strictBool then
        [ PhpAssign elVar resBody.expr
        , PhpAssign accVar (combine (PhpVar accVar) (PhpVar elVar))
        ]
      else
        [ PhpAssign accVar (combine (PhpVar accVar) resBody.expr) ]
  in
    { stmts: resXs.stmts <>
        [ PhpAssign srcVar resXs.expr
        , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
        , PhpAssign accVar memptyExpr
        , PhpAssign iVar (PhpInt 0)
        , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
            ([ PhpAssign xVar elemExpr ] <> resBody.stmts <> stepStmts <> [ incStmt iVar ])
        ]
    , expr: PhpVar accVar
    , nextId: resBody.nextId + 1
    }

-- | Lower an inline `traverseArrayImpl` step body into flat `goto` statements,
-- | deforesting saturated `Just`/`Nothing` and `Right`/`Left` leaves.
translateTravStep :: Translate -> TranslationContext -> TravTarget -> Int -> TcoExpr -> StepOut
translateTravStep translate ctx target nextId =
  translatePureStep translate ctx nextId (\c nid e -> translateTravLeaf translate c target nid e)

translateTravLeaf :: Translate -> TranslationContext -> TravTarget -> Int -> TcoExpr -> StepOut
translateTravLeaf translate ctx target nextId expr = case target.kind of
  TravMaybe
    | Just v <- isCtor1 "Data.Maybe" "Just" expr ->
        let
          res = translateValue translate ctx nextId v
        in
          { stmts: res.stmts <> [ pushStmt target.outVar res.expr, PhpGoto target.nextLabel ]
          , nextId: res.nextId
          }
    | isCtor0 "Data.Maybe" "Nothing" expr ->
        { stmts: [ PhpAssign target.resVar nothingInstance, PhpGoto target.doneLabel ], nextId }
  TravEither
    | Just v <- isCtor1 "Data.Either" "Right" expr ->
        let
          res = translateValue translate ctx nextId v
        in
          { stmts: res.stmts <> [ pushStmt target.outVar res.expr, PhpGoto target.nextLabel ]
          , nextId: res.nextId
          }
    | Just e <- isCtor1 "Data.Either" "Left" expr ->
        let
          res = translateValue translate ctx nextId e
        in
          { stmts:
              res.stmts <>
                [ PhpAssign target.resVar (PhpNew leftClass [ res.expr ])
                , PhpGoto target.doneLabel
                ]
          , nextId: res.nextId
          }
  _ ->
    let
      res = translateValue translate ctx nextId expr
      rVar = "__tr_dyn_" <> show res.nextId
    in
      { stmts:
          res.stmts <> [ PhpAssign rVar res.expr ] <> dynamicDispatch target rVar <>
            [ PhpGoto target.nextLabel ]
      , nextId: res.nextId + 1
      }
