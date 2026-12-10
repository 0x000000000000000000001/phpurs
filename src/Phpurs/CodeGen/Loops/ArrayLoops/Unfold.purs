-- | Direct PHP `while` loop lowering and deforestation for
-- | `Data.Unfoldable.unfoldrArrayImpl`, eliminating per-element `Maybe`/`Tuple`
-- | boxes and helper closure dispatches (`isNothing`/`fromJust`/`fst`/`snd`).
module Phpurs.CodeGen.Loops.ArrayLoops.Unfold
  ( isStandardUnfoldHelpers
  , lowerUnfoldrArray
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , StepOut
  , bindCalleeIfComplex
  , bindLoopVar
  , isCtor0
  , isCtor1
  , isCtor2
  , isCtorField0
  , isCtorTag
  , isQualified
  , justClass
  , matchOneArgAbs
  , peelTco
  , pushStmt
  , translatePureStep
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Pair(..))

-- | Verify that `unfoldrArrayImpl` receives the standard `Data.Maybe` /
-- | `Data.Tuple` accessors (`isNothing`, `fromJust` or its inlined branch,
-- | `fst`, `snd`) so the helper calls can be safely deforested.
isStandardUnfoldHelpers :: TcoExpr -> TcoExpr -> TcoExpr -> TcoExpr -> Boolean
isStandardUnfoldHelpers isNoth fromJ fstE sndE =
  isQualified "Data.Maybe" "isNothing" isNoth
    && isStandardFromJust fromJ
    && isQualified "Data.Tuple" "fst" fstE
    && isQualified "Data.Tuple" "snd" sndE

isStandardFromJust :: TcoExpr -> Boolean
isStandardFromJust expr
  | isQualified "Data.Maybe" "fromJust" expr = true
  | Just abs1 <- matchOneArgAbs expr = case peelTco abs1.body of
      Branch pairs def -> case NEA.toArray pairs, peelTco def of
        [ Pair cond body ], Fail _ ->
          isCtorTag "Data.Maybe" "Just" abs1.pLvl cond
            && isCtorField0 "Data.Maybe" "Just" abs1.pLvl body
        _, _ -> false
      _ -> false
  | otherwise = false

type UnfoldTarget =
  { stateVar :: String
  , outVar :: String
  , nextLabel :: String
  , doneLabel :: String
  }

-- | Lower `Data.Unfoldable.unfoldrArrayImpl` into a flat `while (true)` loop.
lowerUnfoldrArray
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerUnfoldrArray translate ctx nextId fn seed =
  let
    resSeed = translateValue translate ctx nextId seed
    baseId = resSeed.nextId
    target =
      { stateVar: "__uf_s_" <> show baseId
      , outVar: "__uf_out_" <> show baseId
      , nextLabel: "uf_next_" <> show baseId
      , doneLabel: "uf_done_" <> show baseId
      }
  in
    case matchOneArgAbs fn of
      Just abs1 -> lowerUnfoldInline translate ctx target baseId resSeed abs1
      Nothing -> lowerUnfoldDynamic translate ctx target baseId resSeed fn

lowerUnfoldInline
  :: Translate
  -> TranslationContext
  -> UnfoldTarget
  -> Int
  -> TranslationResult
  -> OneArgAbs
  -> TranslationResult
lowerUnfoldInline translate ctx target baseId resSeed abs1 =
  let
    oldS = localId abs1.pId abs1.pLvl
    bodyCtx = bindLoopVar oldS target.stateVar (valueContext ctx)
    stepRes = translatePureStep translate bodyCtx (baseId + 1)
      (\c nid e -> translateUnfoldLeaf translate c target nid e)
      abs1.body
  in
    { stmts:
        resSeed.stmts <>
          [ PhpAssign target.outVar (PhpArray [])
          , PhpAssign target.stateVar resSeed.expr
          , PhpWhile (PhpBoolean true) (stepRes.stmts <> [ PhpLabel target.nextLabel ])
          , PhpLabel target.doneLabel
          ]
    , expr: PhpVar target.outVar
    , nextId: stepRes.nextId
    }

lowerUnfoldDynamic
  :: Translate
  -> TranslationContext
  -> UnfoldTarget
  -> Int
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
lowerUnfoldDynamic translate ctx target baseId resSeed fn =
  let
    resFn = translateValue translate ctx (baseId + 1) fn
    callee = bindCalleeIfComplex ("__uf_fn_" <> show resFn.nextId) resFn.expr
    mVar = "__uf_m_" <> show resFn.nextId
    tVar = "__uf_t_" <> show resFn.nextId
    stepCall = PhpCall callee.expr [ PhpVar target.stateVar ]
  in
    { stmts:
        resSeed.stmts <> resFn.stmts <> callee.stmts <>
          [ PhpAssign target.outVar (PhpArray [])
          , PhpAssign target.stateVar resSeed.expr
          , PhpWhile (PhpBoolean true) (emitDynamicUnfoldStep target mVar tVar stepCall)
          , PhpLabel target.doneLabel
          ]
    , expr: PhpVar target.outVar
    , nextId: resFn.nextId + 1
    }

emitDynamicUnfoldStep :: UnfoldTarget -> String -> String -> PhpExpr -> Array PhpExpr
emitDynamicUnfoldStep target mVar tVar stepExpr =
  [ PhpAssign mVar stepExpr
  , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar mVar) justClass))
      [ PhpGoto target.doneLabel ]
      []
  , PhpAssign tVar (PhpPropertyAccess (PhpVar mVar) "value0")
  , pushStmt target.outVar (PhpPropertyAccess (PhpVar tVar) "value0")
  , PhpAssign target.stateVar (PhpPropertyAccess (PhpVar tVar) "value1")
  ]

translateUnfoldLeaf :: Translate -> TranslationContext -> UnfoldTarget -> Int -> TcoExpr -> StepOut
translateUnfoldLeaf translate ctx target nextId expr
  | isCtor0 "Data.Maybe" "Nothing" expr =
      { stmts: [ PhpGoto target.doneLabel ], nextId }
  | Just inner <- isCtor1 "Data.Maybe" "Just" expr = case isCtor2 "Data.Tuple" "Tuple" inner of
      Just { fst, snd } ->
        let
          resFst = translateValue translate ctx nextId fst
          resSnd = translateValue translate ctx resFst.nextId snd
        in
          { stmts:
              resFst.stmts <> resSnd.stmts <>
                [ pushStmt target.outVar resFst.expr
                , PhpAssign target.stateVar resSnd.expr
                , PhpGoto target.nextLabel
                ]
          , nextId: resSnd.nextId
          }
      Nothing ->
        let
          resT = translateValue translate ctx nextId inner
          tVar = "__uf_t_" <> show resT.nextId
        in
          { stmts:
              resT.stmts <>
                [ PhpAssign tVar resT.expr
                , pushStmt target.outVar (PhpPropertyAccess (PhpVar tVar) "value0")
                , PhpAssign target.stateVar (PhpPropertyAccess (PhpVar tVar) "value1")
                , PhpGoto target.nextLabel
                ]
          , nextId: resT.nextId + 1
          }
  | otherwise =
      let
        resM = translateValue translate ctx nextId expr
        mVar = "__uf_m_" <> show resM.nextId
        tVar = "__uf_t_" <> show resM.nextId
      in
        { stmts:
            resM.stmts
              <> emitDynamicUnfoldStep target mVar tVar resM.expr
              <> [ PhpGoto target.nextLabel ]
        , nextId: resM.nextId + 1
        }
