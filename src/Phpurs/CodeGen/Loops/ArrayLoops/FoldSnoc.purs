-- | In-place COW `Data.Array.snoc` lowering for `Data.Foldable.foldlArray` and
-- | shared step-loop scaffolding used by `FoldScalar`.
module Phpurs.CodeGen.Loops.ArrayLoops.FoldSnoc
  ( buildFoldWhile
  , collectTailLeaves
  , tryLowerSnocFold
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (any)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (matchCall2)
import Phpurs.CodeGen.Loops.Common
  ( StepOut
  , TwoArgAbs
  , bindLoopVars
  , countTcoLevel
  , incStmt
  , isLocalTco
  , peelTco
  , pushStmt
  , translatePureStepWith
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level, Pair(..))

-- | Collect all tail-position leaf expressions beneath `Let` and `Branch`.
collectTailLeaves :: TcoExpr -> Array TcoExpr
collectTailLeaves expr = case peelTco expr of
  Let _ _ _ inner -> collectTailLeaves inner
  Branch pairs def ->
    Array.concatMap (\(Pair _ b) -> collectTailLeaves b) (NEA.toArray pairs)
      <> collectTailLeaves def
  Fail _ -> []
  _ -> [ expr ]

-- | Lower `foldlArray` when at least one tail leaf appends to the accumulator
-- | via `Data.Array.snoc acc elem`, emitting in-place COW `$acc[] = ...` pushes.
tryLowerSnocFold
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryLowerSnocFold translate ctx nextId foldAbs initArg xs =
  if hasTailSnoc foldAbs.p1Lvl foldAbs.body then
    Just (emitSnocFold translate ctx nextId foldAbs initArg xs)
  else Nothing

hasTailSnoc :: Level -> TcoExpr -> Boolean
hasTailSnoc accLvl body = any isAccSnoc (collectTailLeaves body)
  where
  isAccSnoc expr = case matchCall2 "Data.Array" "snoc" expr of
    Just { a } -> isLocalTco accLvl a
    Nothing -> false

-- | Emit the outer indexed `while` loop shared by `FoldScalar` and `FoldSnoc`.
buildFoldWhile
  :: Array PhpExpr
  -> PhpExpr
  -> Int
  -> String
  -> String
  -> Array PhpExpr
  -> PhpExpr
  -> Int
  -> TranslationResult
buildFoldWhile preStmts xsExpr baseId xVar stepLbl stepStmts outExpr nextId =
  let
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        preStmts <>
          [ PhpAssign srcVar xsExpr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                  <> stepStmts
                  <> [ PhpLabel stepLbl, incStmt iVar ]
              )
          ]
    , expr: outExpr
    , nextId
    }

emitSnocFold
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
emitSnocFold translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    stepLbl = "al_sn_next_" <> show baseId
    oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
    oldX = localId foldAbs.p2Id foldAbs.p2Lvl
    xVar = oldX <> "_" <> show (baseId + 1)
    bodyCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldX xVar ] (valueContext ctx)
    stepRes = translatePureStepWith translate bodyCtx [ PhpGoto stepLbl ] (baseId + 2)
      (emitSnocLeaf translate foldAbs.p1Lvl accVar)
      foldAbs.body
  in
    buildFoldWhile (resInit.stmts <> resXs.stmts <> [ PhpAssign accVar resInit.expr ])
      resXs.expr
      baseId
      xVar
      stepLbl
      stepRes.stmts
      (PhpVar accVar)
      stepRes.nextId

-- | Emit a single `snoc` fold leaf: skip no-op self-returns, push directly into
-- | `$accVar` (preserving PHP COW refcount=1, with a temp guard when `elemExpr`
-- | references `accLvl`), or reassign `$accVar` for arbitrary fallback leaves.
emitSnocLeaf :: Translate -> Level -> String -> TranslationContext -> Int -> TcoExpr -> StepOut
emitSnocLeaf translate accLvl accVar ctx nextId leaf = case peelTco leaf of
  Local _ l | l == accLvl -> { stmts: [], nextId }
  _ -> case matchCall2 "Data.Array" "snoc" leaf of
    Just { a, b: elemExpr } | isLocalTco accLvl a ->
      let
        resE = translateValue translate ctx nextId elemExpr
      in
        if countTcoLevel accLvl elemExpr > 0 then
          let
            tmpVar = "__al_sn_v_" <> show resE.nextId
          in
            { stmts: resE.stmts <> [ PhpAssign tmpVar resE.expr, pushStmt accVar (PhpVar tmpVar) ]
            , nextId: resE.nextId + 1
            }
        else
          { stmts: resE.stmts <> [ pushStmt accVar resE.expr ], nextId: resE.nextId }
    _ ->
      let
        resL = translateValue translate ctx nextId leaf
      in
        { stmts: resL.stmts <> [ PhpAssign accVar resL.expr ], nextId: resL.nextId }
