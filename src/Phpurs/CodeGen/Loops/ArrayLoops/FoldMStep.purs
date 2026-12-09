-- | Step-body lowering for pure `Data.Foldable.foldM` over arrays (`Either`,
-- | `Maybe`, and `Identity` monads).
module Phpurs.CodeGen.Loops.ArrayLoops.FoldMStep
  ( FoldMKind(..)
  , FoldMStepTarget
  , translateFoldMStep
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( failMsgStmt
  , leftClass
  , nothingClass
  , nothingInstance
  , peelTco
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

data FoldMKind = FoldMEither | FoldMMaybe | FoldMIdentity

type FoldMStepTarget =
  { mKind :: FoldMKind
  , accVar :: String
  , resVar :: String
  , nextLabel :: String
  , doneLabel :: String
  }

translateFoldMStep
  :: Translate
  -> TranslationContext
  -> FoldMStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateFoldMStep translate ctx target nextId expr = case peelTco expr of
  Let ident lvl val body ->
    translateFoldMLet translate ctx target nextId ident lvl val body
  Branch pairs def ->
    translateFoldMBranch translate ctx target nextId pairs def
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  other ->
    translateFoldMLeaf translate ctx target nextId expr other

translateFoldMLet
  :: Translate
  -> TranslationContext
  -> FoldMStepTarget
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateFoldMLet translate ctx target nextId ident lvl val body =
  if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
    translateFoldMStep translate ctx target nextId body
  else
    let
      oldName = localId ident lvl
      varName = oldName <> "_" <> show nextId
      resVal = translateValue translate ctx nextId val
      newCtx = ctx
        { boundVars = Map.insert oldName varName ctx.boundVars
        , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
        }
      resBody = translateFoldMStep translate newCtx target (resVal.nextId + 1) body
    in
      { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
      , nextId: resBody.nextId
      }

translateFoldMBranch
  :: Translate
  -> TranslationContext
  -> FoldMStepTarget
  -> Int
  -> NEA.NonEmptyArray (Pair TcoExpr)
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateFoldMBranch translate ctx target nextId pairs def =
  let
    acc = foldl
      ( \a (Pair condExpr branchBody) ->
          let
            resCond = translateValue translate ctx a.nextId condExpr
            resB = translateFoldMStep translate ctx target resCond.nextId branchBody
          in
            { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
            , nextId: resB.nextId
            }
      )
      { stmts: [], nextId }
      (NEA.toArray pairs)
    resDef = translateFoldMStep translate ctx target acc.nextId def
  in
    { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }

translateFoldMLeaf
  :: Translate
  -> TranslationContext
  -> FoldMStepTarget
  -> Int
  -> TcoExpr
  -> BackendSyntax TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateFoldMLeaf translate ctx target nextId expr other = case target.mKind, other of
  FoldMEither,
  CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Right")) _ _ _
    [ Tuple _ v ] ->
    let
      res = translateValue translate ctx nextId v
    in
      { stmts: res.stmts <> [ PhpAssign target.accVar res.expr, PhpGoto target.nextLabel ]
      , nextId: res.nextId
      }
  FoldMEither,
  CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Left")) _ _ _
    [ Tuple _ e ] ->
    let
      res = translateValue translate ctx nextId e
    in
      { stmts: res.stmts <>
          [ PhpAssign target.resVar (PhpNew leftClass [ res.expr ]), PhpGoto target.doneLabel ]
      , nextId: res.nextId
      }
  FoldMMaybe,
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
    [ Tuple _ v ] ->
    let
      res = translateValue translate ctx nextId v
    in
      { stmts: res.stmts <> [ PhpAssign target.accVar res.expr, PhpGoto target.nextLabel ]
      , nextId: res.nextId
      }
  FoldMMaybe,
  CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] ->
    { stmts: [ PhpAssign target.resVar nothingInstance, PhpGoto target.doneLabel ]
    , nextId
    }
  _, _ ->
    translateFoldMDynamicStep translate ctx target nextId expr

translateFoldMDynamicStep
  :: Translate
  -> TranslationContext
  -> FoldMStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateFoldMDynamicStep translate ctx target nextId expr =
  let
    res = translateValue translate ctx nextId expr
    tmp = "__fm_dyn_" <> show res.nextId
    stmts = case target.mKind of
      FoldMEither ->
        res.stmts <>
          [ PhpAssign tmp res.expr
          , PhpIf (PhpInstanceOf (PhpVar tmp) leftClass)
              [ PhpAssign target.resVar (PhpVar tmp), PhpGoto target.doneLabel ]
              []
          , PhpAssign target.accVar (PhpPropertyAccess (PhpVar tmp) "value0")
          , PhpGoto target.nextLabel
          ]
      FoldMMaybe ->
        res.stmts <>
          [ PhpAssign tmp res.expr
          , PhpIf (PhpInstanceOf (PhpVar tmp) nothingClass)
              [ PhpAssign target.resVar nothingInstance, PhpGoto target.doneLabel ]
              []
          , PhpAssign target.accVar (PhpPropertyAccess (PhpVar tmp) "value0")
          , PhpGoto target.nextLabel
          ]
      FoldMIdentity ->
        res.stmts <> [ PhpAssign target.accVar res.expr, PhpGoto target.nextLabel ]
  in
    { stmts, nextId: res.nextId + 1 }
