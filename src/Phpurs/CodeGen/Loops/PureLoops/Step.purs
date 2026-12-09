-- | Inline step-body lowering for pure `Control.Monad.Rec.Class` loops
-- | (`tailRec`, `monadRecIdentity`, `monadRecEither`, `monadRecMaybe`).
module Phpurs.CodeGen.Loops.PureLoops.Step
  ( translatePureRecStep
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( doneClass
  , failMsgStmt
  , failedPatternMatchStmt
  , justClass
  , leftClass
  , loopClass
  , nothingClass
  , nothingInstance
  , peelTco
  , rightClass
  )
import Phpurs.CodeGen.Loops.PureLoops.State (emitLoopJump, emitLoopJumpExpr)
import Phpurs.CodeGen.Loops.PureLoops.Support (PureRecKind(..), PureStepTarget)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Pair(..))

translatePureRecStep
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translatePureRecStep translate ctx target nextId expr = case peelTco expr of
  Let ident lvl val body ->
    if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
      translatePureRecStep translate ctx target nextId body
    else
      let
        oldName = localId ident lvl
        varName = oldName <> "_" <> show nextId
        resVal = translateValue translate ctx nextId val
        newCtx = ctx
          { boundVars = Map.insert oldName varName ctx.boundVars
          , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
          }
        resBody = translatePureRecStep translate newCtx target (resVal.nextId + 1) body
      in
        { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
        , nextId: resBody.nextId
        }
  Branch pairs def ->
    translatePureRecBranch translate ctx target nextId pairs def
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  _ ->
    emitPureRecLeaf translate ctx target nextId expr

translatePureRecBranch
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> NEA.NonEmptyArray (Pair TcoExpr)
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translatePureRecBranch translate ctx target nextId pairs def =
  let
    acc = foldl
      ( \a (Pair condExpr branchBody) ->
          let
            resCond = translateValue translate ctx a.nextId condExpr
            resB = translatePureRecStep translate ctx target resCond.nextId branchBody
          in
            { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
            , nextId: resB.nextId
            }
      )
      { stmts: [], nextId }
      (NEA.toArray pairs)
    resDef = translatePureRecStep translate ctx target acc.nextId def
  in
    { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }

wrapDone :: PureRecKind -> PhpExpr -> PhpExpr
wrapDone kind v = case kind of
  RecPure -> v
  RecEither -> PhpNew rightClass [ v ]
  RecMaybe -> PhpNew justClass [ v ]

emitPureRecLeaf
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitPureRecLeaf translate ctx target nextId val = case target.kind of
  RecPure -> emitStepInner translate ctx target nextId val
  RecEither -> emitEitherLeaf translate ctx target nextId val
  RecMaybe -> emitMaybeLeaf translate ctx target nextId val

emitStepInner
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitStepInner translate ctx target nextId inner = case peelTco inner of
  CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
    [ Tuple _ nextArg ] ->
    emitLoopJump translate ctx target.loopState target.loopLabel nextId nextArg
  CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Done")) _ _ _
    [ Tuple _ doneVal ] ->
    let
      res = translateValue translate ctx nextId doneVal
    in
      { stmts: res.stmts
          <> [ PhpAssign target.resVar (wrapDone target.kind res.expr), PhpGoto target.doneLabel ]
      , nextId: res.nextId
      }
  _ ->
    let
      res = translateValue translate ctx nextId inner
    in
      emitDynamicStepDispatch target res.stmts res.expr res.nextId

emitEitherLeaf
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitEitherLeaf translate ctx target nextId val = case peelTco val of
  CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Right")) _ _ _
    [ Tuple _ inner ] ->
    emitStepInner translate ctx target nextId inner
  CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Left")) _ _ _
    [ Tuple _ errVal ] ->
    let
      res = translateValue translate ctx nextId errVal
    in
      { stmts: res.stmts <>
          [ PhpAssign target.resVar (PhpNew leftClass [ res.expr ]), PhpGoto target.doneLabel ]
      , nextId: res.nextId
      }
  _ ->
    emitDynamicWrappedStep translate ctx target nextId val leftClass Nothing rightClass

emitMaybeLeaf
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitMaybeLeaf translate ctx target nextId val = case peelTco val of
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
    [ Tuple _ inner ] ->
    emitStepInner translate ctx target nextId inner
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] ->
    { stmts: [ PhpAssign target.resVar nothingInstance, PhpGoto target.doneLabel ]
    , nextId
    }
  _ ->
    emitDynamicWrappedStep translate ctx target nextId val nothingClass (Just nothingInstance)
      justClass

emitDynamicWrappedStep
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> TcoExpr
  -> String
  -> Maybe PhpExpr
  -> String
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitDynamicWrappedStep translate ctx target nextId val shortClass mbShortVal wrapClass =
  let
    res = translateValue translate ctx nextId val
    tmp = "__prec_dyn_" <> show res.nextId
    innerVal = PhpPropertyAccess (PhpVar tmp) "value0"
    jumpRes = emitLoopJumpExpr target.loopState target.loopLabel (res.nextId + 1)
      (PhpPropertyAccess innerVal "value0")
    shortVal = fromMaybe (PhpVar tmp) mbShortVal
  in
    { stmts:
        res.stmts <>
          [ PhpAssign tmp res.expr
          , PhpIf (PhpInstanceOf (PhpVar tmp) shortClass)
              [ PhpAssign target.resVar shortVal, PhpGoto target.doneLabel ]
              []
          , PhpIf (PhpInstanceOf (PhpVar tmp) wrapClass)
              [ PhpIf (PhpInstanceOf innerVal loopClass)
                  jumpRes.stmts
                  []
              , PhpIf (PhpInstanceOf innerVal doneClass)
                  [ PhpAssign target.resVar
                      (PhpNew wrapClass [ PhpPropertyAccess innerVal "value0" ])
                  , PhpGoto target.doneLabel
                  ]
                  []
              ]
              []
          , failedPatternMatchStmt
          ]
    , nextId: jumpRes.nextId
    }

emitDynamicStepDispatch
  :: PureStepTarget
  -> Array PhpExpr
  -> PhpExpr
  -> Int
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitDynamicStepDispatch target preStmts stepExpr nid =
  let
    tmp = "__prec_step_" <> show nid
    jumpRes = emitLoopJumpExpr target.loopState target.loopLabel (nid + 1)
      (PhpPropertyAccess (PhpVar tmp) "value0")
  in
    { stmts:
        preStmts <>
          [ PhpAssign tmp stepExpr
          , PhpIf (PhpInstanceOf (PhpVar tmp) loopClass)
              jumpRes.stmts
              []
          , PhpIf (PhpInstanceOf (PhpVar tmp) doneClass)
              [ PhpAssign target.resVar
                  (wrapDone target.kind (PhpPropertyAccess (PhpVar tmp) "value0"))
              , PhpGoto target.doneLabel
              ]
              []
          , failedPatternMatchStmt
          ]
    , nextId: jumpRes.nextId
    }
