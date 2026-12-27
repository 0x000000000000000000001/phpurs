-- | Direct PHP loop lowering for pure `Control.Monad.Rec.Class` loops
-- | (`tailRec`, `monadRecIdentity.tailRecM`, `monadRecEither.tailRecM`,
-- | `monadRecMaybe.tailRecM`), with general scalar replacement for
-- | non-escaping loop-state records.
module Phpurs.CodeGen.Loops.PureLoops
  ( translatePureRecCall
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue, translateValues)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , applyExtraArgs
  , bindCalleeIfComplex
  , bindLoopVar
  , bindScalarLoopVar
  , doneClass
  , failedPatternMatchStmt
  , flattenAnyCall
  , justClass
  , leftClass
  , loopClass
  , matchLetOneArgAbs
  , nothingClass
  , nothingInstance
  , peelTco
  , rightClass
  , translateLetFrames
  )
import Phpurs.CodeGen.Loops.PureLoops.State (findScalarRecordKeys)
import Phpurs.CodeGen.Loops.PureLoops.Step (translatePureRecStep)
import Phpurs.CodeGen.Loops.PureLoops.Support (LoopState(..), PureRecCall, PureRecKind(..))
import Phpurs.CodeGen.Loops.ScalarRecord (emitScalarInit)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

-- | Lower saturated pure `tailRec`/`tailRecM` calls into flat PHP `goto`/`while`
-- | loops, preserving any over-applied trailing arguments.
translatePureRecCall
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
translatePureRecCall translate ctx nextId expr = do
  call <- matchPureRecCall expr
  let
    lowered = case matchLetOneArgAbs call.stepFn of
      Just { lets, abs: absInfo } ->
        let
          letRes = translateLetFrames translate (valueContext ctx) nextId lets
          inner = lowerInlinePureRec translate ctx letRes.ctx letRes.nextId call.kind absInfo
            call.initArg
        in
          inner { stmts = letRes.stmts <> inner.stmts }
      Nothing ->
        lowerDynamicPureRec translate ctx nextId call.kind call.stepFn call.initArg
  pure (applyExtraArgs translate ctx lowered call.extraArgs)

-- | Recognize saturated calls to `tailRec`, `tailRecM dict`, or `dict.tailRecM`
-- | for `Identity`, `Either`, and `Maybe`.
matchPureRecCall :: TcoExpr -> Maybe PureRecCall
matchPureRecCall expr =
  let
    Tuple head args = flattenAnyCall expr
  in
    case peelTco head of
      Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "tailRec")) ->
        matchStepInitArgs RecPure args
      Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "tailRecM")) ->
        case Array.uncons args of
          Just { head: dict, tail: rest0 } -> do
            kind <- matchPureMonadRecDict dict
            matchStepInitArgs kind rest0
          Nothing -> Nothing
      Accessor dict (GetProp "tailRecM") -> do
        kind <- matchPureMonadRecDict dict
        matchStepInitArgs kind args
      _ -> Nothing

matchStepInitArgs :: PureRecKind -> Array TcoExpr -> Maybe PureRecCall
matchStepInitArgs kind args = case Array.uncons args of
  Just { head: stepFn, tail: rest1 } ->
    case Array.uncons rest1 of
      Just { head: initArg, tail: extraArgs } ->
        Just { kind, stepFn, initArg, extraArgs }
      Nothing -> Nothing
  Nothing -> Nothing

matchPureMonadRecDict :: TcoExpr -> Maybe PureRecKind
matchPureMonadRecDict expr = case peelTco expr of
  Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident name)) ->
    case name of
      "monadRecIdentity" -> Just RecPure
      "monadRecEither" -> Just RecEither
      "monadRecMaybe" -> Just RecMaybe
      _ -> Nothing
  _ -> Nothing

-- | Inline step function lowering + optional loop-state record scalar replacement.
lowerInlinePureRec
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> OneArgAbs
  -> TcoExpr
  -> TranslationResult
lowerInlinePureRec translate initCtx stepBaseCtx nextId kind absInfo initArg =
  let
    loopLabel = "tco_pure_loop_" <> show nextId
    doneLabel = "tco_pure_done_" <> show nextId
    resVar = "__prec_res_" <> show nextId
    oldParam = localId absInfo.pId absInfo.pLvl
  in
    case findScalarRecordKeys kind absInfo.pLvl absInfo.body of
      Just keys ->
        lowerInlineScalarRec translate initCtx stepBaseCtx nextId kind oldParam loopLabel resVar
          doneLabel
          keys
          absInfo.body
          initArg
      Nothing ->
        lowerInlineBoxedRec translate initCtx stepBaseCtx nextId kind oldParam loopLabel resVar
          doneLabel
          absInfo.body
          initArg

lowerInlineScalarRec
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> String
  -> String
  -> String
  -> String
  -> Array String
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerInlineScalarRec
  translate
  initCtx
  stepBaseCtx
  nextId
  kind
  oldParam
  loopLabel
  resVar
  doneLabel
  keys
  body
  initArg =
  let
    baseId = nextId + 1
    fields = Array.mapWithIndex
      (\idx key -> { key, var: "__sr_" <> show baseId <> "_" <> show idx })
      keys
    fieldMap = foldl (\m f -> Map.insert f.key f.var m) Map.empty fields
    initId = baseId + Array.length fields
    initRes = emitScalarInit translate initCtx initId fields fieldMap initArg
    stepCtx = bindScalarLoopVar oldParam fieldMap stepBaseCtx
    target = { kind, loopState: ScalarRecord fields fieldMap, loopLabel, resVar, doneLabel }
    stepRes = translatePureRecStep translate stepCtx target initRes.nextId body
  in
    { stmts:
        initRes.stmts
          <> [ PhpAssign resVar PhpNull, PhpLabel loopLabel ]
          <> stepRes.stmts
          <> [ PhpLabel doneLabel ]
    , expr: PhpVar resVar
    , nextId: stepRes.nextId
    }

lowerInlineBoxedRec
  :: Translate
  -> TranslationContext
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> String
  -> String
  -> String
  -> String
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerInlineBoxedRec
  translate
  initCtx
  stepBaseCtx
  nextId
  kind
  oldParam
  loopLabel
  resVar
  doneLabel
  body
  initArg =
  let
    resInit = translateValue translate initCtx (nextId + 1) initArg
    paramVar = oldParam <> "_" <> show resInit.nextId
    stepCtx = bindLoopVar oldParam paramVar stepBaseCtx
    target = { kind, loopState: BoxedParam paramVar, loopLabel, resVar, doneLabel }
    stepRes = translatePureRecStep translate stepCtx target (resInit.nextId + 1) body
  in
    { stmts:
        resInit.stmts
          <> [ PhpAssign paramVar resInit.expr, PhpAssign resVar PhpNull, PhpLabel loopLabel ]
          <> stepRes.stmts
          <> [ PhpLabel doneLabel ]
    , expr: PhpVar resVar
    , nextId: stepRes.nextId
    }

-- | Non-inline step function lowering (flat while loop; unpacks partial
-- | applications of top-level functions into direct calls without wrapper closures).
lowerDynamicPureRec
  :: Translate
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerDynamicPureRec translate ctx nextId kind stepFn initArg =
  case matchPartialVarStep stepFn of
    Just { head, partialArgs } ->
      lowerDirectPartialPureRec translate ctx nextId kind head partialArgs initArg
    Nothing ->
      let
        resFn = translateValue translate ctx nextId stepFn
        resInit = translateValue translate ctx resFn.nextId initArg
        baseId = resInit.nextId
        stepVar = "__prec_step_" <> show baseId
        resVar = "__prec_res_" <> show baseId
        callee = bindCalleeIfComplex ("__prec_fn_" <> show baseId) resFn.expr
        mkCall arg = PhpCall callee.expr [ arg ]
        loopStmts = buildDynamicLoopStmts kind stepVar resVar mkCall (mkCall resInit.expr)
      in
        { stmts: resFn.stmts <> callee.stmts <> resInit.stmts <> loopStmts
        , expr: PhpVar resVar
        , nextId: baseId + 1
        }

matchPartialVarStep :: TcoExpr -> Maybe { head :: TcoExpr, partialArgs :: Array TcoExpr }
matchPartialVarStep expr = case flattenAnyCall expr of
  Tuple head partialArgs | not (Array.null partialArgs) -> case peelTco head of
    Var (Qualified (Just _) _) -> Just { head, partialArgs }
    _ -> Nothing
  _ -> Nothing

lowerDirectPartialPureRec
  :: Translate
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> TcoExpr
  -> Array TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerDirectPartialPureRec translate ctx nextId kind head partialArgs initArg =
  let
    resHead = translateValue translate ctx nextId head
    resArgs = translateValues translate ctx resHead.nextId partialArgs
    resInit = translateValue translate ctx resArgs.nextId initArg
    baseId = resInit.nextId
    bound = Array.mapWithIndex
      ( \i e -> case e of
          PhpVar _ -> { stmt: [], ref: e }
          PhpInt _ -> { stmt: [], ref: e }
          PhpNumber _ -> { stmt: [], ref: e }
          PhpString _ -> { stmt: [], ref: e }
          PhpBoolean _ -> { stmt: [], ref: e }
          _ ->
            let
              v = "__prec_a_" <> show baseId <> "_" <> show i
            in
              { stmt: [ PhpAssign v e ], ref: PhpVar v }
      )
      resArgs.exprs
    bindStmts = Array.concatMap _.stmt bound
    argRefs = map _.ref bound
    stepVar = "__prec_step_" <> show baseId
    resVar = "__prec_res_" <> show baseId
    mkCall arg = PhpCall resHead.expr (Array.snoc argRefs arg)
    loopStmts = buildDynamicLoopStmts kind stepVar resVar mkCall (mkCall resInit.expr)
  in
    { stmts: resHead.stmts <> resArgs.stmts <> bindStmts <> resInit.stmts <> loopStmts
    , expr: PhpVar resVar
    , nextId: baseId + 1
    }

buildDynamicLoopStmts
  :: PureRecKind -> String -> String -> (PhpExpr -> PhpExpr) -> PhpExpr -> Array PhpExpr
buildDynamicLoopStmts kind stepVar resVar mkCall initCall = case kind of
  RecPure ->
    [ PhpAssign stepVar initCall
    , PhpWhile (PhpInstanceOf (PhpVar stepVar) loopClass)
        [ PhpAssign stepVar (mkCall (PhpPropertyAccess (PhpVar stepVar) "value0")) ]
    , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar stepVar) doneClass))
        [ failedPatternMatchStmt ]
        []
    , PhpAssign resVar (PhpPropertyAccess (PhpVar stepVar) "value0")
    ]
  RecEither ->
    buildWrappedWhileLoop stepVar resVar mkCall initCall leftClass (PhpVar stepVar) rightClass
  RecMaybe ->
    buildWrappedWhileLoop stepVar resVar mkCall initCall nothingClass nothingInstance justClass

-- | Emit a flat `while` loop for a non-inline `Either`/`Maybe` `tailRecM` step
-- | function: iterate while wrapped in `wrapClass(Loop _)`, short-circuit on
-- | `shortClass`, and re-wrap `Done` in `wrapClass`.
buildWrappedWhileLoop
  :: String
  -> String
  -> (PhpExpr -> PhpExpr)
  -> PhpExpr
  -> String
  -> PhpExpr
  -> String
  -> Array PhpExpr
buildWrappedWhileLoop stepVar resVar mkCall initCall shortClass shortVal wrapClass =
  let
    inner = PhpPropertyAccess (PhpVar stepVar) "value0"
    isLoop = PhpBinOp "&&"
      (PhpInstanceOf (PhpVar stepVar) wrapClass)
      (PhpInstanceOf inner loopClass)
    isDone = PhpBinOp "&&"
      (PhpInstanceOf (PhpVar stepVar) wrapClass)
      (PhpInstanceOf inner doneClass)
  in
    [ PhpAssign stepVar initCall
    , PhpWhile isLoop
        [ PhpAssign stepVar (mkCall (PhpPropertyAccess inner "value0")) ]
    , PhpIf (PhpInstanceOf (PhpVar stepVar) shortClass)
        [ PhpAssign resVar shortVal ]
        [ PhpIf isDone
            [ PhpAssign resVar (PhpNew wrapClass [ PhpPropertyAccess inner "value0" ]) ]
            [ failedPatternMatchStmt ]
        ]
    ]
