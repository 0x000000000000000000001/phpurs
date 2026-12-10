-- | Step-body lowering and short-circuit dispatch for
-- | `Data.Traversable.traverseArrayImpl` over `Maybe` and `Either`.
module Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep
  ( TravTarget
  , TraverseKind(..)
  , dynamicDispatch
  , translateTravStep
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( StepOut
  , isCtor0
  , isCtor1
  , justClass
  , leftClass
  , nothingInstance
  , pushStmt
  , translatePureStep
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)

data TraverseKind = TravMaybe | TravEither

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
