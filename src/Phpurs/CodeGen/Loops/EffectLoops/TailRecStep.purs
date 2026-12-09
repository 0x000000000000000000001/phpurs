-- | Step-body lowering for inlined `Effect` and `ST` `tailRecM` loops.
module Phpurs.CodeGen.Loops.EffectLoops.TailRecStep
  ( EffectStepTarget
  , translateTailRecStep
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( doneClass
  , failMsgStmt
  , failedPatternMatchStmt
  , loopClass
  , peelTco
  )
import Phpurs.CodeGen.Loops.EffectLoops.Support (discardEffectStmt)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

type EffectStepTarget =
  { paramVar :: String
  , loopLabel :: String
  , resVar :: String
  , doneLabel :: String
  }

translateTailRecStep
  :: Translate
  -> TranslationContext
  -> EffectStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateTailRecStep translate ctx target nextId expr = case peelTco expr of
  EffectDefer inner -> translateTailRecStep translate ctx target nextId inner
  EffectPure val -> emitTailRecStepValue translate ctx target nextId val
  EffectBind ident lvl val body ->
    translateTailRecBind translate ctx target nextId ident lvl val body
  Let ident lvl val body ->
    translateTailRecLet translate ctx target nextId ident lvl val body
  Branch pairs def ->
    translateTailRecBranch translate ctx target nextId pairs def
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  _ ->
    let
      res = translate ((valueContext ctx) { inEffectBlock = true }) nextId expr
      stepExpr = executeIfOpaque expr res.expr
    in
      emitTailRecDynamicDispatch target res.stmts stepExpr res.nextId

translateTailRecBind
  :: Translate
  -> TranslationContext
  -> EffectStepTarget
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateTailRecBind translate ctx target nextId ident lvl val body =
  let
    resVal = translate ((valueContext ctx) { inEffectBlock = true }) nextId val
    valExpr = executeIfOpaque val resVal.expr
  in
    if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
      let
        execStmt = discardEffectStmt val resVal.expr
        resBody = translateTailRecStep translate ctx target resVal.nextId body
      in
        { stmts: resVal.stmts <> execStmt <> resBody.stmts, nextId: resBody.nextId }
    else
      let
        oldName = localId ident lvl
        varName = oldName <> "_" <> show resVal.nextId
        newBound = Map.insert oldName varName ctx.boundVars
        resBody = translateTailRecStep translate (ctx { boundVars = newBound }) target
          (resVal.nextId + 1)
          body
      in
        { stmts: resVal.stmts <> [ PhpAssign varName valExpr ] <> resBody.stmts
        , nextId: resBody.nextId
        }

translateTailRecLet
  :: Translate
  -> TranslationContext
  -> EffectStepTarget
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateTailRecLet translate ctx target nextId ident lvl val body =
  if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
    translateTailRecStep translate ctx target nextId body
  else
    let
      oldName = localId ident lvl
      varName = oldName <> "_" <> show nextId
      resVal = translateValue translate ctx nextId val
      newBound = Map.insert oldName varName ctx.boundVars
      resBody = translateTailRecStep translate (ctx { boundVars = newBound }) target
        (resVal.nextId + 1)
        body
    in
      { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
      , nextId: resBody.nextId
      }

translateTailRecBranch
  :: Translate
  -> TranslationContext
  -> EffectStepTarget
  -> Int
  -> NEA.NonEmptyArray (Pair TcoExpr)
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translateTailRecBranch translate ctx target nextId pairs def =
  let
    acc = foldl
      ( \a (Pair condExpr branchBody) ->
          let
            resCond = translateValue translate ctx a.nextId condExpr
            resB = translateTailRecStep translate ctx target resCond.nextId branchBody
          in
            { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
            , nextId: resB.nextId
            }
      )
      { stmts: [], nextId }
      (NEA.toArray pairs)
    resDef = translateTailRecStep translate ctx target acc.nextId def
  in
    { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }

emitTailRecStepValue
  :: Translate
  -> TranslationContext
  -> EffectStepTarget
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitTailRecStepValue translate ctx target nextId val = case peelTco val of
  CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
    [ Tuple _ nextArg ] ->
    let
      res = translateValue translate ctx nextId nextArg
    in
      { stmts: res.stmts <> [ PhpAssign target.paramVar res.expr, PhpGoto target.loopLabel ]
      , nextId: res.nextId
      }
  CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Done")) _ _ _
    [ Tuple _ doneVal ] ->
    let
      res = translateValue translate ctx nextId doneVal
    in
      { stmts: res.stmts <> [ PhpAssign target.resVar res.expr, PhpGoto target.doneLabel ]
      , nextId: res.nextId
      }
  _ ->
    let
      res = translateValue translate ctx nextId val
    in
      emitTailRecDynamicDispatch target res.stmts res.expr res.nextId

emitTailRecDynamicDispatch
  :: EffectStepTarget
  -> Array PhpExpr
  -> PhpExpr
  -> Int
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitTailRecDynamicDispatch target preStmts stepExpr nid =
  let
    tmp = "__trec_dyn_" <> show nid
  in
    { stmts:
        preStmts <>
          [ PhpAssign tmp stepExpr
          , PhpIf (PhpInstanceOf (PhpVar tmp) loopClass)
              [ PhpAssign target.paramVar (PhpPropertyAccess (PhpVar tmp) "value0")
              , PhpGoto target.loopLabel
              ]
              []
          , PhpIf (PhpInstanceOf (PhpVar tmp) doneClass)
              [ PhpAssign target.resVar (PhpPropertyAccess (PhpVar tmp) "value0")
              , PhpGoto target.doneLabel
              ]
              []
          , failedPatternMatchStmt
          ]
    , nextId: nid + 1
    }
