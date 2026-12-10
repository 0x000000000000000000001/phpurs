-- | Step-body lowering and short-circuit dispatch for
-- | `Data.Traversable.traverseArrayImpl` over `Maybe` and `Either`.
module Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep
  ( TraverseKind(..)
  , TravTarget
  , dynamicDispatch
  , isCtor1
  , translateTravStep
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (pushStmt)
import Phpurs.CodeGen.Loops.Common
  ( failMsgStmt
  , flattenAnyCall
  , isQualified
  , justClass
  , leftClass
  , nothingInstance
  , peelTco
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Pair(..))

data TraverseKind = TravMaybe | TravEither

type TravTarget =
  { kind :: TraverseKind
  , outVar :: String
  , resVar :: String
  , nextLabel :: String
  , doneLabel :: String
  }

isCtor1 :: String -> String -> TcoExpr -> Maybe TcoExpr
isCtor1 mn cn e = case peelTco e of
  CtorSaturated (Qualified (Just (ModuleName m)) (Ident i)) _ _ _ [ Tuple _ v ]
    | m == mn && i == cn -> Just v
  _ -> case flattenAnyCall e of
    Tuple head [ v ] | isQualified mn cn head -> Just v
    _ -> Nothing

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

translateTravStep
  :: Translate
  -> TranslationContext
  -> TravTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateTravStep translate ctx target nextId expr = case peelTco expr of
  Let ident lvl val body ->
    if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
      translateTravStep translate ctx target nextId body
    else
      let
        oldName = localId ident lvl
        varName = oldName <> "_" <> show nextId
        resVal = translateValue translate ctx nextId val
        newCtx = ctx
          { boundVars = Map.insert oldName varName ctx.boundVars
          , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
          }
        resBody = translateTravStep translate newCtx target (resVal.nextId + 1) body
      in
        { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
        , nextId: resBody.nextId
        }
  Branch pairs def ->
    let
      acc = foldl
        ( \a (Pair condExpr branchBody) ->
            let
              resCond = translateValue translate ctx a.nextId condExpr
              resB = translateTravStep translate ctx target resCond.nextId branchBody
            in
              { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
              , nextId: resB.nextId
              }
        )
        { stmts: [], nextId }
        (NEA.toArray pairs)
      resDef = translateTravStep translate ctx target acc.nextId def
    in
      { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  _ ->
    translateTravLeaf translate ctx target nextId expr

translateTravLeaf
  :: Translate
  -> TranslationContext
  -> TravTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateTravLeaf translate ctx target nextId expr = case target.kind of
  TravMaybe
    | Just v <- isCtor1 "Data.Maybe" "Just" expr ->
        let
          res = translateValue translate ctx nextId v
        in
          { stmts: res.stmts <> [ pushStmt target.outVar res.expr, PhpGoto target.nextLabel ]
          , nextId: res.nextId
          }
    | isQualified "Data.Maybe" "Nothing" expr || isNothingCtor expr ->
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
  where
  isNothingCtor e = case peelTco e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
    _ -> false
