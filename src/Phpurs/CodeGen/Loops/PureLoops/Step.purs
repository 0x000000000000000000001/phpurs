-- | Inline step-body lowering for pure `Control.Monad.Rec.Class` loops
-- | (`tailRec`, `monadRecIdentity`, `monadRecEither`, `monadRecMaybe`).
module Phpurs.CodeGen.Loops.PureLoops.Step
  ( translatePureRecStep
  ) where

import Prelude

import Data.Maybe (Maybe(..), fromMaybe)
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( StepOut
  , doneClass
  , failedPatternMatchStmt
  , isCtor0
  , isCtor1
  , justClass
  , leftClass
  , loopClass
  , nothingClass
  , nothingInstance
  , rightClass
  , translatePureStep
  )
import Phpurs.CodeGen.Loops.PureLoops.State (emitLoopJump, emitLoopJumpExpr)
import Phpurs.CodeGen.Loops.PureLoops.Support (PureRecKind(..), PureStepTarget)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

-- | Lower a pure `tailRec`/`tailRecM` step body into flat `goto` statements,
-- | deforesting saturated `Loop`/`Done`/`Right`/`Left`/`Just`/`Nothing` leaves.
translatePureRecStep
  :: Translate -> TranslationContext -> PureStepTarget -> Int -> TcoExpr -> StepOut
translatePureRecStep translate ctx target nextId =
  translatePureStep translate ctx nextId (\c nid e -> emitPureRecLeaf translate c target nid e)

wrapDone :: PureRecKind -> PhpExpr -> PhpExpr
wrapDone kind v = case kind of
  RecPure -> v
  RecEither -> PhpNew rightClass [ v ]
  RecMaybe -> PhpNew justClass [ v ]

emitPureRecLeaf :: Translate -> TranslationContext -> PureStepTarget -> Int -> TcoExpr -> StepOut
emitPureRecLeaf translate ctx target nextId val = case target.kind of
  RecPure -> emitStepInner translate ctx target nextId val
  RecEither -> emitEitherLeaf translate ctx target nextId val
  RecMaybe -> emitMaybeLeaf translate ctx target nextId val

emitStepInner :: Translate -> TranslationContext -> PureStepTarget -> Int -> TcoExpr -> StepOut
emitStepInner translate ctx target nextId inner
  | Just nextArg <- isCtor1 "Control.Monad.Rec.Class" "Loop" inner =
      emitLoopJump translate ctx target.loopState target.loopLabel nextId nextArg
  | Just doneVal <- isCtor1 "Control.Monad.Rec.Class" "Done" inner =
      let
        res = translateValue translate ctx nextId doneVal
      in
        { stmts: res.stmts
            <> [ PhpAssign target.resVar (wrapDone target.kind res.expr), PhpGoto target.doneLabel ]
        , nextId: res.nextId
        }
  | otherwise =
      let
        res = translateValue translate ctx nextId inner
      in
        emitDynamicStepDispatch target res.stmts res.expr res.nextId

emitEitherLeaf :: Translate -> TranslationContext -> PureStepTarget -> Int -> TcoExpr -> StepOut
emitEitherLeaf translate ctx target nextId val
  | Just inner <- isCtor1 "Data.Either" "Right" val =
      emitStepInner translate ctx target nextId inner
  | Just errVal <- isCtor1 "Data.Either" "Left" val =
      let
        res = translateValue translate ctx nextId errVal
      in
        { stmts: res.stmts <>
            [ PhpAssign target.resVar (PhpNew leftClass [ res.expr ]), PhpGoto target.doneLabel ]
        , nextId: res.nextId
        }
  | otherwise =
      emitDynamicWrappedStep translate ctx target nextId val leftClass Nothing rightClass

emitMaybeLeaf :: Translate -> TranslationContext -> PureStepTarget -> Int -> TcoExpr -> StepOut
emitMaybeLeaf translate ctx target nextId val
  | Just inner <- isCtor1 "Data.Maybe" "Just" val =
      emitStepInner translate ctx target nextId inner
  | isCtor0 "Data.Maybe" "Nothing" val =
      { stmts: [ PhpAssign target.resVar nothingInstance, PhpGoto target.doneLabel ]
      , nextId
      }
  | otherwise =
      emitDynamicWrappedStep translate ctx target nextId val nothingClass (Just nothingInstance)
        justClass

-- | Emit runtime dispatch for a dynamic `Either`/`Maybe`-wrapped `Step` leaf:
-- | short-circuit on `shortClass` (`Left`/`Nothing`), unpack `wrapClass`
-- | (`Right`/`Just`) into `Loop` or `Done`, and fail on unexpected shapes.
emitDynamicWrappedStep
  :: Translate
  -> TranslationContext
  -> PureStepTarget
  -> Int
  -> TcoExpr
  -> String
  -> Maybe PhpExpr
  -> String
  -> StepOut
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
              [ PhpIf (PhpInstanceOf innerVal loopClass) jumpRes.stmts []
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

-- | Emit runtime dispatch for an unwrapped dynamic `Step` expression (`Loop`
-- | jumps back to `loopLabel`, `Done` writes `resVar` and jumps to `doneLabel`).
emitDynamicStepDispatch :: PureStepTarget -> Array PhpExpr -> PhpExpr -> Int -> StepOut
emitDynamicStepDispatch target preStmts stepExpr nid =
  let
    tmp = "__prec_step_" <> show nid
    jumpRes = emitLoopJumpExpr target.loopState target.loopLabel (nid + 1)
      (PhpPropertyAccess (PhpVar tmp) "value0")
  in
    { stmts:
        preStmts <>
          [ PhpAssign tmp stepExpr
          , PhpIf (PhpInstanceOf (PhpVar tmp) loopClass) jumpRes.stmts []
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
