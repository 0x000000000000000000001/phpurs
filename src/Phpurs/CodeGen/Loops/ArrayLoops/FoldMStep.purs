-- | Step-body lowering and short-circuit dispatch for pure `Data.Foldable.foldM`
-- | over arrays in `Either` and `Maybe`.
module Phpurs.CodeGen.Loops.ArrayLoops.FoldMStep
  ( ShortCircuitMonad(..)
  , emitFoldMDynamicDispatch
  , translateFoldMStep
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( StepOut
  , isCtor0
  , isCtor1
  , leftClass
  , nothingClass
  , nothingInstance
  , translatePureStep
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

data ShortCircuitMonad = ScEither | ScMaybe

type FoldMStepTarget =
  { mKind :: ShortCircuitMonad
  , accVar :: String
  , resVar :: String
  , nextLabel :: String
  , doneLabel :: String
  }

-- | Emit runtime short-circuit check and payload extraction for a dynamic
-- | `Either`/`Maybe` step result stored in `$stepVar`.
emitFoldMDynamicDispatch
  :: ShortCircuitMonad -> String -> String -> String -> String -> Array PhpExpr
emitFoldMDynamicDispatch mKind stepVar accVar resVar doneLabel = case mKind of
  ScEither ->
    [ PhpIf (PhpInstanceOf (PhpVar stepVar) leftClass)
        [ PhpAssign resVar (PhpVar stepVar), PhpGoto doneLabel ]
        []
    , PhpAssign accVar (PhpPropertyAccess (PhpVar stepVar) "value0")
    ]
  ScMaybe ->
    [ PhpIf (PhpInstanceOf (PhpVar stepVar) nothingClass)
        [ PhpAssign resVar nothingInstance, PhpGoto doneLabel ]
        []
    , PhpAssign accVar (PhpPropertyAccess (PhpVar stepVar) "value0")
    ]

-- | Lower an inline `foldM` step body into flat `goto` statements, deforesting
-- | saturated `Right`/`Left` and `Just`/`Nothing` leaves.
translateFoldMStep
  :: Translate -> TranslationContext -> FoldMStepTarget -> Int -> TcoExpr -> StepOut
translateFoldMStep translate ctx target nextId =
  translatePureStep translate ctx nextId (\c nid e -> translateFoldMLeaf translate c target nid e)

translateFoldMLeaf
  :: Translate -> TranslationContext -> FoldMStepTarget -> Int -> TcoExpr -> StepOut
translateFoldMLeaf translate ctx target nextId expr = case target.mKind of
  ScEither
    | Just v <- isCtor1 "Data.Either" "Right" expr ->
        let
          res = translateValue translate ctx nextId v
        in
          { stmts: res.stmts <> [ PhpAssign target.accVar res.expr, PhpGoto target.nextLabel ]
          , nextId: res.nextId
          }
    | Just e <- isCtor1 "Data.Either" "Left" expr ->
        let
          res = translateValue translate ctx nextId e
        in
          { stmts: res.stmts <>
              [ PhpAssign target.resVar (PhpNew leftClass [ res.expr ]), PhpGoto target.doneLabel ]
          , nextId: res.nextId
          }
  ScMaybe
    | Just v <- isCtor1 "Data.Maybe" "Just" expr ->
        let
          res = translateValue translate ctx nextId v
        in
          { stmts: res.stmts <> [ PhpAssign target.accVar res.expr, PhpGoto target.nextLabel ]
          , nextId: res.nextId
          }
    | isCtor0 "Data.Maybe" "Nothing" expr ->
        { stmts: [ PhpAssign target.resVar nothingInstance, PhpGoto target.doneLabel ]
        , nextId
        }
  _ ->
    let
      res = translateValue translate ctx nextId expr
      tmp = "__fm_dyn_" <> show res.nextId
      dispatch = emitFoldMDynamicDispatch target.mKind tmp target.accVar target.resVar
        target.doneLabel
    in
      { stmts: res.stmts <> [ PhpAssign tmp res.expr ] <> dispatch
          <> [ PhpGoto target.nextLabel ]
      , nextId: res.nextId + 1
      }
