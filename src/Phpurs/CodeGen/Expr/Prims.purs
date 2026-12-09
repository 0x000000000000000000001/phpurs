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
import Phpurs.CodeGen.Intrinsics.Strings (tryTranslateSplitLength)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Operators (isLogicalShortCircuit, translateOperator1, translateOperator2)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendEffect(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendSyntax(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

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
    safeCtorName = String.replaceAll (Pattern "'") (Replacement "_prime_") ctorName
    absClass = case mbMod of
      Just (ModuleName m) -> "\\" <> String.replaceAll (Pattern ".") (Replacement "\\") m <> "\\"
        <> String.replaceAll (Pattern ".") (Replacement "_") m
        <> "_"
        <> safeCtorName
      Nothing -> "\\" <> String.replaceAll (Pattern "_") (Replacement "\\") ctx.moduleName <> "\\"
        <> ctx.moduleName
        <> "_"
        <> safeCtorName
    accArgs = translateValues translate ctx nextId (map (\(Tuple _ val) -> val) args)
    body = PhpNew absClass accArgs.exprs
  in
    { stmts: accArgs.stmts, expr: body, nextId: accArgs.nextId }

translateCtorDef
  :: Translate -> TranslationContext -> Int -> String -> Array String -> TranslationResult
translateCtorDef _translate ctx nextId ctorName fields =
  let
    safeCtorName = String.replaceAll (Pattern "'") (Replacement "_prime_") ctorName
    absClass = "\\" <> String.replaceAll (Pattern "_") (Replacement "\\") ctx.moduleName <> "\\"
      <> ctx.moduleName
      <> "_"
      <> safeCtorName
    numFields = Array.length fields
    body = PhpNew absClass (map PhpVar fields)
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
      , Just localName <- peelNullableLocalName e
      , Just info <- Map.lookup localName ctx.nullableMaybeVars ->
          { stmts: [], expr: unboxedMaybeTagCond (tag == "Just") info, nextId }
    Op1 OpArrayLength e@(TcoExpr _ _) ->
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
    Op1 op1 e@(TcoExpr _ _) ->
      let
        resE = translateValue translate ctx nextId e
      in
        { stmts: resE.stmts, expr: translateOperator1 op1 resE.expr, nextId: resE.nextId }
    Op2 op2 e1@(TcoExpr _ _) e2@(TcoExpr _ _) ->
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
    lazyRight = isLogicalShortCircuit op2 && not (Array.null res2.stmts)
  in
    if lazyRight then
      let
        tmpName = "__sc_" <> show res2.nextId
        cond = case op2 of
          OpBooleanOr -> PhpUnaryOp "!" (PhpVar tmpName)
          _ -> PhpVar tmpName
        rhsEndsWithGoto = case Array.last res2.stmts of
          Just (PhpGoto _) -> true
          _ -> false
        rhsBody =
          if rhsEndsWithGoto then res2.stmts
          else res2.stmts <> [ PhpAssign tmpName res2.expr ]
        scStmts =
          res1.stmts
            <>
              [ PhpAssign tmpName res1.expr
              , PhpIf cond rhsBody []
              ]
      in
        { stmts: scStmts, expr: PhpVar tmpName, nextId: res2.nextId + 1 }
    else
      { stmts: res1.stmts <> res2.stmts
      , expr: translateOperator2 op2 res1.expr res2.expr
      , nextId: res2.nextId
      }

flattenRightLogical :: BackendOperator2 -> TcoExpr -> TcoExpr -> Tuple TcoExpr TcoExpr
flattenRightLogical op2 acc rhs@(TcoExpr ann syntax) = case syntax of
  Syn.Typed _ inner -> flattenRightLogical op2 acc inner
  Syn.TypeApp inner _ -> flattenRightLogical op2 acc inner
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
  { stmts: [ PhpThrow (PhpRaw ("\"" <> msg <> " at \" . __FILE__ . \":\" . __LINE__")) ]
  , expr: PhpNull
  , nextId
  }

peelNullableLocalName :: TcoExpr -> Maybe String
peelNullableLocalName (TcoExpr _ syntax) = case syntax of
  Local ident level -> Just (localId ident level)
  Typed _ inner -> peelNullableLocalName inner
  Syn.TypeApp inner _ -> peelNullableLocalName inner
  _ -> Nothing
