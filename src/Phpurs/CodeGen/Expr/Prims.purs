-- | Constructor, primitive-operator and effect rules for expression
-- | translation.
module Phpurs.CodeGen.Expr.Prims
  ( translateCtorDef
  , translateCtorSaturated
  , translateFail
  , translatePrimEffect
  , translatePrimOp
  , translatePrimUndefined
  , translateTypeApp
  ) where

import Prelude

import Data.Array as Array
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, UnboxedMaybe(..))
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , endsWithGoto
  , peelLocalName
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Intrinsics.Strings (tryTranslateSplitLength)
import Phpurs.CodeGen.Operators (isLogicalShortCircuit, translateOperator1, translateOperator2)
import Phpurs.CodeGen.TcoHelpers (failMsgStmt, qualifyCtorName)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendEffect(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendSyntax(..)
  )

translateCtorSaturated
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe ModuleName
  -> String
  -> Array (Tuple String TcoExpr)
  -> TranslationResult
translateCtorSaturated translate ctx nextId mbMod ctorName args =
  let
    rawMod = case mbMod of
      Just (ModuleName m) -> m
      Nothing -> ctx.rawModuleName
    absClass = qualifyCtorName rawMod ctorName
    accArgs = translateValues translate ctx nextId (map (\(Tuple _ val) -> val) args)
    body = PhpNew absClass accArgs.exprs
  in
    { stmts: accArgs.stmts, expr: body, nextId: accArgs.nextId }

translateCtorDef
  :: Translate -> TranslationContext -> Int -> String -> Array String -> TranslationResult
translateCtorDef _translate ctx nextId ctorName fields =
  let
    absClass = qualifyCtorName ctx.rawModuleName ctorName
    numFields = Array.length fields
    body = PhpNew absClass (map PhpVar fields)
    -- Nullary `CtorDef` values cache one instance in `$GLOBALS['__phpurs_data0_*']`
    -- (top-level nullary classes also expose `::$instance` for direct references).
    safeCtorNameStr = String.replaceAll (Pattern "'") (Replacement "\\'") ctorName
    singletonKey = "__phpurs_data0_" <> ctx.moduleName <> "_" <> safeCtorNameStr
    singletonBody = PhpBinOp "??=" (PhpGlobalSlot singletonKey) body
  in
    if numFields == 0 then { stmts: [], expr: singletonBody, nextId }
    else
      { stmts: []
      , expr: PhpFunction [] (map (\n -> { name: n, type_: "" }) fields) "" [ PhpReturn body ]
      , nextId
      }

translatePrimOp
  :: Translate -> TranslationContext -> Int -> BackendOperator TcoExpr -> TranslationResult
translatePrimOp translate ctx nextId op =
  case op of
    Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Maybe")) (Ident tag))) e
      | (tag == "Just" || tag == "Nothing")
      , Just localName <- peelLocalName e
      , Just info <- Map.lookup localName ctx.unboxedMaybeVars ->
          { stmts: [], expr: unboxedMaybeTagCond (tag == "Just") info, nextId }
    Op1 OpArrayLength e ->
      case tryTranslateSplitLength translate ctx nextId e of
        Just fused -> fused
        Nothing ->
          let
            resE = translateValue translate ctx nextId e
          in
            { stmts: resE.stmts
            , expr: translateOperator1 OpArrayLength resE.expr
            , nextId: resE.nextId
            }
    Op1 op1 e ->
      let
        resE = translateValue translate ctx nextId e
      in
        { stmts: resE.stmts, expr: translateOperator1 op1 resE.expr, nextId: resE.nextId }
    Op2 op2 e1 e2 ->
      translateOp2 translate ctx nextId op2 e1 e2

translateOp2
  :: Translate
  -> TranslationContext
  -> Int
  -> BackendOperator2
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
translateOp2 translate ctx nextId op2 e1 e2 =
  let
    -- `&&` and `||` short-circuit: preserve tail position on the rightmost
    -- operand and flatten right-nested chains (`a && (b && tail)`) into one
    -- left guard so boolean-guarded self-recursion compiles into a flat loop.
    rhsTail = isLogicalShortCircuit op2
      && ctx.isTail
      && not ctx.inEffectBlock
      && not (Array.null ctx.loops)
    Tuple leftExpr rightExpr =
      if rhsTail then flattenRightLogical op2 e1 e2 else Tuple e1 e2
    res1 = translateValue translate ctx nextId leftExpr
    res2 =
      if rhsTail then translate ctx res1.nextId rightExpr
      else translateValue translate ctx res1.nextId rightExpr
  in
    if isLogicalShortCircuit op2 && not (Array.null res2.stmts) then
      emitLazyShortCircuit op2 res1 res2
    else
      { stmts: res1.stmts <> res2.stmts
      , expr: translateOperator2 op2 res1.expr res2.expr
      , nextId: res2.nextId
      }

emitLazyShortCircuit
  :: BackendOperator2 -> TranslationResult -> TranslationResult -> TranslationResult
emitLazyShortCircuit op2 res1 res2 =
  let
    tmpName = "__sc_" <> show res2.nextId
    cond = case op2 of
      OpBooleanOr -> PhpUnaryOp "!" (PhpVar tmpName)
      _ -> PhpVar tmpName
    rhsBody =
      if endsWithGoto res2.stmts then res2.stmts
      else res2.stmts <> [ PhpAssign tmpName res2.expr ]
    scStmts =
      res1.stmts
        <>
          [ PhpAssign tmpName res1.expr
          , PhpIf cond rhsBody []
          ]
  in
    { stmts: scStmts, expr: PhpVar tmpName, nextId: res2.nextId + 1 }

flattenRightLogical :: BackendOperator2 -> TcoExpr -> TcoExpr -> Tuple TcoExpr TcoExpr
flattenRightLogical op2 acc rhs@(TcoExpr ann syntax) = case syntax of
  Typed _ inner -> flattenRightLogical op2 acc inner
  TypeApp inner _ -> flattenRightLogical op2 acc inner
  PrimOp (Op2 op2' l r) | op2' == op2 ->
    flattenRightLogical op2 (TcoExpr ann (PrimOp (Op2 op2 acc l))) r
  _ -> Tuple acc rhs

unboxedMaybeTagCond :: Boolean -> UnboxedMaybe -> PhpExpr
unboxedMaybeTagCond isJust = case _ of
  NonNegMaybe v -> PhpBinOp (if isJust then ">=" else "<") (PhpVar v) (PhpInt 0)
  NullableMaybe v -> PhpBinOp (if isJust then "!==" else "===") (PhpVar v) PhpNull
  FlaggedMaybe { flagVar } -> if isJust then PhpVar flagVar else PhpUnaryOp "!" (PhpVar flagVar)

translatePrimEffect
  :: Translate -> TranslationContext -> Int -> BackendEffect TcoExpr -> TranslationResult
translatePrimEffect translate ctx nextId effect =
  case effect of
    EffectRefNew val ->
      let
        res = translateValue translate ctx nextId val
      in
        { stmts: res.stmts
        , expr: PhpAssocArray [ { key: "value", value: res.expr } ]
        , nextId: res.nextId
        }
    EffectRefRead ref ->
      let
        res = translateValue translate ctx nextId ref
      in
        { stmts: res.stmts
        , expr: PhpPropertyAccess res.expr "value"
        , nextId: res.nextId
        }
    EffectRefWrite ref val ->
      let
        resRef = translateValue translate ctx nextId ref
        resVal = translateValue translate ctx resRef.nextId val
      in
        { stmts: resRef.stmts <> resVal.stmts
        , expr: PhpAssignExpr (PhpPropertyAccess resRef.expr "value") resVal.expr
        , nextId: resVal.nextId
        }

translatePrimUndefined :: Translate -> Int -> TranslationResult
translatePrimUndefined _translate nextId =
  { stmts: [], expr: PhpNull, nextId }

translateTypeApp :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateTypeApp translate ctx nextId a =
  translate ctx nextId a

translateFail :: Translate -> Int -> String -> TranslationResult
translateFail _translate nextId msg =
  { stmts: [ failMsgStmt msg ]
  , expr: PhpNull
  , nextId
  }
