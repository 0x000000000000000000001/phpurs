-- | Direct PHP `while` loop lowering for `foldlArray` (with producer fusion,
-- | `\array_sum` fast path, scalar-record replacement, and COW `snoc` pushes)
-- | and `foldrArray`, for both inline lambdas and top-level function references.
module Phpurs.CodeGen.Loops.ArrayLoops.Fold
  ( lowerFoldlArray
  , lowerFoldlArrayVar
  , lowerFoldrArray
  , lowerFoldrArrayVar
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.ArrayLoops.FoldFuse
  ( FoldLoopResult
  , emitFoldProducer
  , matchFoldProducer2
  )
import Phpurs.CodeGen.Loops.ArrayLoops.FoldScalar (tryLowerOptimizedFoldl)
import Phpurs.CodeGen.Loops.ArrayLoops.Support (isNonListIterableCond)
import Phpurs.CodeGen.Loops.Common (TwoArgAbs, bindLoopVars, decStmt, incStmt, peelTco)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendOperator(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendSyntax(..)
  , Level
  )

-- | Lower `Data.Foldable.foldlArray foldAbs initArg xs`, fusing known upstream
-- | producers or applying specialized scalar-record / `snoc` / `\array_sum`
-- | lowerings before falling back to a plain `while` loop.
lowerFoldlArray
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldlArray translate ctx nextId foldAbs initArg xs =
  case matchFoldProducer2 xs of
    Just { producer, source } ->
      let
        resInit = translateValue translate ctx nextId initArg
        resXs = translateValue translate ctx resInit.nextId source
        loopRes = emitFoldProducer translate ctx resXs.nextId producer foldAbs resInit.expr
          resXs.expr
      in
        finishFusedFold resInit resXs loopRes
    Nothing -> case tryLowerOptimizedFoldl translate ctx nextId foldAbs initArg xs of
      Just optRes -> optRes
      Nothing -> lowerFoldlArrayPlain translate ctx nextId foldAbs initArg xs

finishFusedFold :: TranslationResult -> TranslationResult -> FoldLoopResult -> TranslationResult
finishFusedFold resInit resXs loopRes =
  { stmts: resInit.stmts <> resXs.stmts <> loopRes.stmts
  , expr: PhpVar loopRes.accVar
  , nextId: loopRes.nextId
  }

lowerFoldlArrayPlain
  :: Translate
  -> TranslationContext
  -> Int
  -> TwoArgAbs
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerFoldlArrayPlain translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
  in
    case tryLowerArraySum translate ctx resInit foldAbs xs true of
      Just sumRes -> sumRes
      Nothing ->
        let
          resXs = translateValue translate ctx resInit.nextId xs
          baseId = resXs.nextId
          accVar = "__al_acc_" <> show baseId
          srcVar = "__al_src_" <> show baseId
          lenVar = "__al_len_" <> show baseId
          iVar = "__al_i_" <> show baseId
          oldAcc = localId foldAbs.p1Id foldAbs.p1Lvl
          oldX = localId foldAbs.p2Id foldAbs.p2Lvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = bindLoopVars [ Tuple oldAcc accVar, Tuple oldX xVar ] (valueContext ctx)
          resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
                , PhpAssign iVar (PhpInt 0)
                , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                    ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                        <> resBody.stmts
                        <> [ PhpAssign accVar resBody.expr, incStmt iVar ]
                    )
                ]
          , expr: PhpVar accVar
          , nextId: resBody.nextId
          }

-- | Lower `foldl (+)` / `foldr (+)` over `Int` arrays and `foldl (+) 0.0` over
-- | `Number` arrays to PHP `\array_sum`. For `Number`, `0.0 + \array_sum($xs)`
-- | is required because PHP `\array_sum([])` returns `int(0)` rather than
-- | `float(0.0)`, and `isLeft` must be `true` because float addition is not
-- | associative.
tryLowerArraySum
  :: Translate
  -> TranslationContext
  -> TranslationResult
  -> TwoArgAbs
  -> TcoExpr
  -> Boolean
  -> Maybe TranslationResult
tryLowerArraySum translate ctx resInit foldAbs xs isLeft =
  case matchSumOp foldAbs.p1Lvl foldAbs.p2Lvl foldAbs.body of
    Just OpIntAddKind ->
      let
        resXs = translateValue translate ctx resInit.nextId xs
        sumExpr = PhpNamedCall "\\array_sum" [ resXs.expr ]
        rawExpr = case resInit.expr of
          PhpInt 0 -> sumExpr
          initExpr -> PhpBinOp "+" initExpr sumExpr
        outExpr = PhpBinOp ">>" (PhpBinOp "<<" rawExpr (PhpInt 32)) (PhpInt 32)
      in
        Just { stmts: resInit.stmts <> resXs.stmts, expr: outExpr, nextId: resXs.nextId }
    Just OpNumAddKind | isLeft, PhpNumber z <- resInit.expr, z == 0.0 && not (1.0 / z < 0.0) ->
      let
        resXs = translateValue translate ctx resInit.nextId xs
      in
        Just
          { stmts: resInit.stmts <> resXs.stmts
          , expr: PhpBinOp "+" (PhpNumber 0.0) (PhpNamedCall "\\array_sum" [ resXs.expr ])
          , nextId: resXs.nextId
          }
    _ -> Nothing

data SumOpKind = OpIntAddKind | OpNumAddKind

matchSumOp :: Level -> Level -> TcoExpr -> Maybe SumOpKind
matchSumOp l1 l2 body = case peelTco body of
  PrimOp (Op2 (OpIntNum OpAdd) a b) | isPairLocals l1 l2 a b -> Just OpIntAddKind
  PrimOp (Op2 (OpNumberNum OpAdd) a b) | isPairLocals l1 l2 a b -> Just OpNumAddKind
  _ -> Nothing

isPairLocals :: Level -> Level -> TcoExpr -> TcoExpr -> Boolean
isPairLocals l1 l2 a b = case peelTco a, peelTco b of
  Local _ la, Local _ lb -> (la == l1 && lb == l2) || (la == l2 && lb == l1)
  _, _ -> false

-- | Lower `foldlArray fn initArg xs` for a top-level function ref `fn`, falling
-- | back to `Data.Foldable.foldlArray` if `$src` is not a dense PHP list.
lowerFoldlArrayVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldlArrayVar translate ctx nextId fn initArg xs =
  let
    resFn = translateValue translate ctx nextId fn
    resInit = translateValue translate ctx resFn.nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    lenVar = "__al_len_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign srcVar resXs.expr
          , PhpIf (isNonListIterableCond srcVar)
              [ PhpAssign accVar
                  ( PhpCall (PhpGlobalVar (Just [ "Data", "Foldable" ]) "foldlArray")
                      [ resFn.expr, PhpVar accVar, PhpVar srcVar ]
                  )
              ]
              [ PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar srcVar ])
              , PhpAssign iVar (PhpInt 0)
              , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
                  [ PhpAssign accVar
                      ( PhpCall resFn.expr
                          [ PhpVar accVar, PhpArrayIndex (PhpVar srcVar) (PhpVar iVar) ]
                      )
                  , incStmt iVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }

-- | Lower `Data.Foldable.foldrArray foldAbs initArg xs` (using `\array_sum` for
-- | integer addition or a reverse-indexed `while` loop otherwise).
lowerFoldrArray
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldrArray translate ctx nextId foldAbs initArg xs =
  let
    resInit = translateValue translate ctx nextId initArg
  in
    case tryLowerArraySum translate ctx resInit foldAbs xs false of
      Just sumRes -> sumRes
      Nothing ->
        let
          resXs = translateValue translate ctx resInit.nextId xs
          baseId = resXs.nextId
          accVar = "__al_acc_" <> show baseId
          srcVar = "__al_src_" <> show baseId
          iVar = "__al_i_" <> show baseId
          oldX = localId foldAbs.p1Id foldAbs.p1Lvl
          oldAcc = localId foldAbs.p2Id foldAbs.p2Lvl
          xVar = oldX <> "_" <> show (baseId + 1)
          bodyCtx = bindLoopVars [ Tuple oldX xVar, Tuple oldAcc accVar ] (valueContext ctx)
          resBody = translateValue translate bodyCtx (baseId + 2) foldAbs.body
        in
          { stmts:
              resInit.stmts <> resXs.stmts <>
                [ PhpAssign accVar resInit.expr
                , PhpAssign srcVar resXs.expr
                , PhpAssign iVar
                    (PhpBinOp "-" (PhpNamedCall "\\count" [ PhpVar srcVar ]) (PhpInt 1))
                , PhpWhile (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
                    ( [ PhpAssign xVar (PhpArrayIndex (PhpVar srcVar) (PhpVar iVar)) ]
                        <> resBody.stmts
                        <> [ PhpAssign accVar resBody.expr, decStmt iVar ]
                    )
                ]
          , expr: PhpVar accVar
          , nextId: resBody.nextId
          }

-- | Lower `foldrArray fn initArg xs` for a top-level function ref `fn`, falling
-- | back to `Data.Foldable.foldrArray` if `$src` is not a dense PHP list.
lowerFoldrArrayVar
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
lowerFoldrArrayVar translate ctx nextId fn initArg xs =
  let
    resFn = translateValue translate ctx nextId fn
    resInit = translateValue translate ctx resFn.nextId initArg
    resXs = translateValue translate ctx resInit.nextId xs
    baseId = resXs.nextId
    accVar = "__al_acc_" <> show baseId
    srcVar = "__al_src_" <> show baseId
    iVar = "__al_i_" <> show baseId
  in
    { stmts:
        resFn.stmts <> resInit.stmts <> resXs.stmts <>
          [ PhpAssign accVar resInit.expr
          , PhpAssign srcVar resXs.expr
          , PhpIf (isNonListIterableCond srcVar)
              [ PhpAssign accVar
                  ( PhpCall (PhpGlobalVar (Just [ "Data", "Foldable" ]) "foldrArray")
                      [ resFn.expr, PhpVar accVar, PhpVar srcVar ]
                  )
              ]
              [ PhpAssign iVar (PhpBinOp "-" (PhpNamedCall "\\count" [ PhpVar srcVar ]) (PhpInt 1))
              , PhpWhile (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
                  [ PhpAssign accVar
                      ( PhpCall resFn.expr
                          [ PhpArrayIndex (PhpVar srcVar) (PhpVar iVar), PhpVar accVar ]
                      )
                  , decStmt iVar
                  ]
              ]
          ]
    , expr: PhpVar accVar
    , nextId: baseId + 1
    }
