-- | Direct PHP lowering for `Data.Eq.eqArray` dictionary calls and
-- | `Data.Eq.eqArrayImpl`, eliminating per-call dictionary and closure allocations.
module Phpurs.CodeGen.Loops.ArrayLoops.Eq
  ( lowerEqArrayDict
  , lowerEqArrayImpl
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common
  ( TwoArgAbs
  , bindLoopVars
  , incStmt
  , matchTwoArgAbs
  , peelTco
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

-- | Primitive `Eq` instances safe for direct PHP array `===`. `eqNumber` is
-- | intentionally excluded because PHP `===` on floats has edge-case divergence
-- | (e.g. `NaN` and numeric representation mismatches) vs PureScript `eqNumber`.
isPrimEqDict :: TcoExpr -> Boolean
isPrimEqDict e = case peelTco e of
  Var (Qualified (Just (ModuleName "Data.Eq")) (Ident name)) ->
    name == "eqInt" || name == "eqString" || name == "eqChar" || name == "eqBoolean"
  _ -> false

isPrimEqImpl :: TcoExpr -> Boolean
isPrimEqImpl e = case peelTco e of
  Var (Qualified (Just (ModuleName "Data.Eq")) (Ident name)) ->
    name == "eqIntImpl" || name == "eqStringImpl" || name == "eqCharImpl" || name == "eqBooleanImpl"
  _ -> false

-- | Lower `(eqArray dict).eq xs ys` to `===` for primitive instances or a flat
-- | element-wise comparison loop otherwise.
lowerEqArrayDict
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerEqArrayDict translate ctx nextId dict xs ys
  | isPrimEqDict dict = lowerPrimEqArray translate ctx nextId xs ys
  | otherwise =
      let
        resDict = translateValue translate ctx nextId dict
        resXs = translateValue translate ctx resDict.nextId xs
        resYs = translateValue translate ctx resXs.nextId ys
        baseId = resYs.nextId
        fnVar = "__eq_fn_" <> show baseId
      in
        lowerDynamicEqLoop baseId
          ( resDict.stmts <> resXs.stmts <> resYs.stmts <>
              [ PhpAssign fnVar (PhpRecordAccess resDict.expr "eq") ]
          )
          fnVar
          resXs.expr
          resYs.expr

-- | Lower `Data.Eq.eqArrayImpl eqFn xs ys` to `===` for primitive comparators,
-- | an inlined loop for 2-arg lambdas, or a dynamic loop otherwise.
lowerEqArrayImpl
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerEqArrayImpl translate ctx nextId eqFn xs ys
  | isPrimEqImpl eqFn = lowerPrimEqArray translate ctx nextId xs ys
  | Just abs2 <- matchTwoArgAbs eqFn = lowerInlineEqLoop translate ctx nextId abs2 xs ys
  | otherwise =
      let
        resFn = translateValue translate ctx nextId eqFn
        resXs = translateValue translate ctx resFn.nextId xs
        resYs = translateValue translate ctx resXs.nextId ys
        baseId = resYs.nextId
        fnVar = "__eq_fn_" <> show baseId
      in
        lowerDynamicEqLoop baseId
          (resFn.stmts <> resXs.stmts <> resYs.stmts <> [ PhpAssign fnVar resFn.expr ])
          fnVar
          resXs.expr
          resYs.expr

lowerPrimEqArray
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TranslationResult
lowerPrimEqArray translate ctx nextId xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
  in
    { stmts: resXs.stmts <> resYs.stmts
    , expr: PhpBinOp "===" resXs.expr resYs.expr
    , nextId: resYs.nextId
    }

lowerDynamicEqLoop
  :: Int -> Array PhpExpr -> String -> PhpExpr -> PhpExpr -> TranslationResult
lowerDynamicEqLoop baseId preStmts fnVar xsExpr ysExpr =
  buildEqLoop baseId preStmts xsExpr ysExpr (baseId + 1) \aVar bVar iVar ->
    { stmts: []
    , expr: PhpCall (PhpVar fnVar)
        [ PhpArrayIndex (PhpVar aVar) (PhpVar iVar)
        , PhpArrayIndex (PhpVar bVar) (PhpVar iVar)
        ]
    }

lowerInlineEqLoop
  :: Translate -> TranslationContext -> Int -> TwoArgAbs -> TcoExpr -> TcoExpr -> TranslationResult
lowerInlineEqLoop translate ctx nextId abs2 xs ys =
  let
    resXs = translateValue translate ctx nextId xs
    resYs = translateValue translate ctx resXs.nextId ys
    baseId = resYs.nextId
    old1 = localId abs2.p1Id abs2.p1Lvl
    old2 = localId abs2.p2Id abs2.p2Lvl
    v1 = old1 <> "_" <> show (baseId + 1)
    v2 = old2 <> "_" <> show (baseId + 2)
    bodyCtx = bindLoopVars [ Tuple old1 v1, Tuple old2 v2 ] (valueContext ctx)
    stepRes = translateValue translate bodyCtx (baseId + 3) abs2.body
  in
    buildEqLoop baseId (resXs.stmts <> resYs.stmts) resXs.expr resYs.expr stepRes.nextId
      \aVar bVar iVar ->
        { stmts:
            [ PhpAssign v1 (PhpArrayIndex (PhpVar aVar) (PhpVar iVar))
            , PhpAssign v2 (PhpArrayIndex (PhpVar bVar) (PhpVar iVar))
            ] <> stepRes.stmts
        , expr: stepRes.expr
        }

buildEqLoop
  :: Int
  -> Array PhpExpr
  -> PhpExpr
  -> PhpExpr
  -> Int
  -> (String -> String -> String -> { stmts :: Array PhpExpr, expr :: PhpExpr })
  -> TranslationResult
buildEqLoop baseId preStmts xsExpr ysExpr finalNextId mkCmp =
  let
    aVar = "__eq_a_" <> show baseId
    bVar = "__eq_b_" <> show baseId
    lenVar = "__eq_n_" <> show baseId
    iVar = "__eq_i_" <> show baseId
    resVar = "__eq_res_" <> show baseId
    doneLbl = "eq_done_" <> show baseId
    cmp = mkCmp aVar bVar iVar
  in
    { stmts:
        preStmts <>
          [ PhpAssign aVar xsExpr
          , PhpAssign bVar ysExpr
          , PhpAssign lenVar (PhpNamedCall "\\count" [ PhpVar aVar ])
          , PhpAssign resVar (PhpBoolean true)
          , PhpIf (PhpBinOp "!==" (PhpVar lenVar) (PhpNamedCall "\\count" [ PhpVar bVar ]))
              [ PhpAssign resVar (PhpBoolean false), PhpGoto doneLbl ]
              []
          , PhpAssign iVar (PhpInt 0)
          , PhpWhile (PhpBinOp "<" (PhpVar iVar) (PhpVar lenVar))
              ( cmp.stmts <>
                  [ PhpIf (PhpUnaryOp "!" cmp.expr)
                      [ PhpAssign resVar (PhpBoolean false), PhpGoto doneLbl ]
                      []
                  , incStmt iVar
                  ]
              )
          , PhpLabel doneLbl
          ]
    , expr: PhpVar resVar
    , nextId: finalNextId
    }
