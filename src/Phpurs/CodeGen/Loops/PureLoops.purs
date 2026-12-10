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
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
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
  , matchOneArgAbs
  , nothingClass
  , nothingInstance
  , peelTco
  , rightClass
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
    lowered = case matchOneArgAbs call.stepFn of
      Just absInfo ->
        lowerInlinePureRec translate ctx nextId call.kind absInfo call.initArg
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
  -> Int
  -> PureRecKind
  -> OneArgAbs
  -> TcoExpr
  -> TranslationResult
lowerInlinePureRec translate ctx nextId kind absInfo initArg =
  let
    loopLabel = "tco_pure_loop_" <> show nextId
    doneLabel = "tco_pure_done_" <> show nextId
    resVar = "__prec_res_" <> show nextId
    oldParam = localId absInfo.pId absInfo.pLvl
  in
    case findScalarRecordKeys kind absInfo.pLvl absInfo.body of
      Just keys ->
        lowerInlineScalarRec translate ctx nextId kind oldParam loopLabel resVar doneLabel keys
          absInfo.body
          initArg
      Nothing ->
        lowerInlineBoxedRec translate ctx nextId kind oldParam loopLabel resVar doneLabel
          absInfo.body
          initArg

lowerInlineScalarRec
  :: Translate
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
lowerInlineScalarRec translate ctx nextId kind oldParam loopLabel resVar doneLabel keys body initArg =
  let
    baseId = nextId + 1
    fields = Array.mapWithIndex
      (\idx key -> { key, var: "__sr_" <> show baseId <> "_" <> show idx })
      keys
    fieldMap = foldl (\m f -> Map.insert f.key f.var m) Map.empty fields
    initId = baseId + Array.length fields
    initRes = emitScalarInit translate ctx initId fields fieldMap initArg
    stepCtx = bindScalarLoopVar oldParam fieldMap (valueContext ctx)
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
  -> Int
  -> PureRecKind
  -> String
  -> String
  -> String
  -> String
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerInlineBoxedRec translate ctx nextId kind oldParam loopLabel resVar doneLabel body initArg =
  let
    resInit = translateValue translate ctx (nextId + 1) initArg
    paramVar = oldParam <> "_" <> show resInit.nextId
    stepCtx = bindLoopVar oldParam paramVar (valueContext ctx)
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

-- | Non-inline step function lowering (flat while loop, zero wrapper closures).
lowerDynamicPureRec
  :: Translate
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerDynamicPureRec translate ctx nextId kind stepFn initArg =
  let
    resFn = translateValue translate ctx nextId stepFn
    resInit = translateValue translate ctx resFn.nextId initArg
    baseId = resInit.nextId
    stepVar = "__prec_step_" <> show baseId
    resVar = "__prec_res_" <> show baseId
    callee = bindCalleeIfComplex ("__prec_fn_" <> show baseId) resFn.expr
    initCall = PhpCall callee.expr [ resInit.expr ]
    loopStmts = buildDynamicLoopStmts kind stepVar resVar callee.expr initCall
  in
    { stmts: resFn.stmts <> callee.stmts <> resInit.stmts <> loopStmts
    , expr: PhpVar resVar
    , nextId: baseId + 1
    }

buildDynamicLoopStmts :: PureRecKind -> String -> String -> PhpExpr -> PhpExpr -> Array PhpExpr
buildDynamicLoopStmts kind stepVar resVar fnExpr initCall = case kind of
  RecPure ->
    [ PhpAssign stepVar initCall
    , PhpWhile (PhpInstanceOf (PhpVar stepVar) loopClass)
        [ PhpAssign stepVar (PhpCall fnExpr [ PhpPropertyAccess (PhpVar stepVar) "value0" ]) ]
    , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar stepVar) doneClass))
        [ failedPatternMatchStmt ]
        []
    , PhpAssign resVar (PhpPropertyAccess (PhpVar stepVar) "value0")
    ]
  RecEither ->
    buildWrappedWhileLoop stepVar resVar fnExpr initCall leftClass (PhpVar stepVar) rightClass
  RecMaybe ->
    buildWrappedWhileLoop stepVar resVar fnExpr initCall nothingClass nothingInstance justClass

-- | Emit a flat `while` loop for a non-inline `Either`/`Maybe` `tailRecM` step
-- | function: iterate while wrapped in `wrapClass(Loop _)`, short-circuit on
-- | `shortClass`, and re-wrap `Done` in `wrapClass`.
buildWrappedWhileLoop
  :: String -> String -> PhpExpr -> PhpExpr -> String -> PhpExpr -> String -> Array PhpExpr
buildWrappedWhileLoop stepVar resVar fnExpr initCall shortClass shortVal wrapClass =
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
        [ PhpAssign stepVar (PhpCall fnExpr [ PhpPropertyAccess inner "value0" ]) ]
    , PhpIf (PhpInstanceOf (PhpVar stepVar) shortClass)
        [ PhpAssign resVar shortVal ]
        [ PhpIf isDone
            [ PhpAssign resVar (PhpNew wrapClass [ PhpPropertyAccess inner "value0" ]) ]
            [ failedPatternMatchStmt ]
        ]
    ]
