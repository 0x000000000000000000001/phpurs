-- | Top-level dispatch for curried primitive intrinsics across `Data.Ord`,
-- | `Data.Enum`, core constructors, `Data.Show`, `Data.Array.NonEmpty`,
-- | `Data.Int`, `Data.Number`, strings, `Data.Lazy`, and records.
module Phpurs.CodeGen.Intrinsics.Primitives
  ( translatePrimitiveIntrinsic
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue, translateValues)
import Phpurs.CodeGen.Intrinsics.CodeUnits (translateCodeUnitsIntrinsic)
import Phpurs.CodeGen.Intrinsics.Common
  ( bindSimple
  , isPrimOrdImpl
  , peelExpr
  , translatePrimOrdImpl
  , translateSemiringIntrinsic
  )
import Phpurs.CodeGen.Intrinsics.RecordLazy
  ( translateLazyIntrinsic
  , translateRecordBuilderIntrinsic
  , translateRecordUnsafeIntrinsic
  )
import Phpurs.CodeGen.Intrinsics.Strings (translateStringIntrinsic)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translatePrimitiveIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translatePrimitiveIntrinsic translate ctx nextId flatFn flatArgs = case peelExpr flatFn of
  Var (Qualified (Just (ModuleName modName)) (Ident fnName)) ->
    dispatchPrimitiveMod translate ctx nextId modName fnName flatArgs
  UncurriedApp innerFn [ lt, eq, gt ]
    | Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) <- peelExpr innerFn
    , isPrimOrdImpl name
    , [ x, y ] <- flatArgs ->
        translatePrimOrdImpl translate ctx nextId name lt eq gt x y
  _ -> Nothing

dispatchPrimitiveMod
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchPrimitiveMod translate ctx nextId modName fnName flatArgs = case modName of
  "Data.Ord" -> case flatArgs of
    [ lt, eq, gt, x, y ] | isPrimOrdImpl fnName ->
      translatePrimOrdImpl translate ctx nextId fnName lt eq gt x y
    _ -> Nothing
  "Data.Enum" -> translateEnumIntrinsic translate ctx nextId fnName flatArgs
  "Data.Tuple" -> translateCtorIntrinsic translate ctx nextId modName fnName flatArgs
  "Data.List.Types" -> translateCtorIntrinsic translate ctx nextId modName fnName flatArgs
  "Data.Maybe" -> translateCtorIntrinsic translate ctx nextId modName fnName flatArgs
  "Data.Either" -> translateCtorIntrinsic translate ctx nextId modName fnName flatArgs
  "Data.Show" -> translateShowIntrinsic translate ctx nextId fnName flatArgs
  "Data.Array.NonEmpty" -> translateNonEmptyArrayIntrinsic translate ctx nextId fnName flatArgs
  "Data.Int" -> translateIntIntrinsic translate ctx nextId fnName flatArgs
  "Data.Semiring" -> translateSemiringIntrinsic translate ctx nextId fnName flatArgs
  "Data.Number" -> translateNumberIntrinsic translate ctx nextId fnName flatArgs
  "Data.String.CodeUnits" -> translateCodeUnitsIntrinsic translate ctx nextId fnName flatArgs
  "Data.Lazy" -> translateLazyIntrinsic translate ctx nextId fnName flatArgs
  "Record.Unsafe" -> translateRecordUnsafeIntrinsic translate ctx nextId fnName flatArgs
  "Record.Builder" -> translateRecordBuilderIntrinsic translate ctx nextId fnName flatArgs
  _ -> translateStringIntrinsic translate ctx nextId modName fnName flatArgs

translateEnumIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateEnumIntrinsic translate ctx nextId fnName args = case fnName, args of
  "toCharCode", [ arg ] -> Just (lowerToCharCode translate ctx nextId arg)
  "fromCharCode", [ arg ] -> Just (lowerFromCharCode translate ctx nextId arg)
  "charToEnum", [ arg ] -> Just (lowerCharToEnum translate ctx nextId arg)
  _, _ -> Nothing

lowerToCharCode :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerToCharCode translate ctx nextId arg =
  let
    resArg = translateValue translate ctx nextId arg
    bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
    b0Var = "__b0_" <> show bindArg.nextId
    fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_tomajCharmajCode__phpurs_exact"
      [ bindArg.ref ]
  in
    { stmts: resArg.stmts <> bindArg.stmts
        <> [ PhpAssign b0Var (PhpNamedCall "\\ord" [ PhpArrayIndex bindArg.ref (PhpInt 0) ]) ]
    , expr: PhpTernary (PhpBinOp "<" (PhpVar b0Var) (PhpInt Budget.asciiLimit))
        (PhpVar b0Var)
        fallback
    , nextId: bindArg.nextId + 1
    }

lowerFromCharCode :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerFromCharCode translate ctx nextId arg =
  let
    resArg = translateValue translate ctx nextId arg
    bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
    inAscii = PhpBinOp "&&"
      (PhpBinOp ">=" bindArg.ref (PhpInt 0))
      (PhpBinOp "<" bindArg.ref (PhpInt Budget.asciiLimit))
    fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_frommajCharmajCode__phpurs_exact"
      [ bindArg.ref ]
  in
    { stmts: resArg.stmts <> bindArg.stmts
    , expr: PhpTernary inAscii (PhpNamedCall "\\chr" [ bindArg.ref ]) fallback
    , nextId: bindArg.nextId
    }

lowerCharToEnum :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerCharToEnum translate ctx nextId arg =
  let
    resArg = translateValue translate ctx nextId arg
    bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
    inAscii = PhpBinOp "&&"
      (PhpBinOp ">=" bindArg.ref (PhpInt 0))
      (PhpBinOp "<" bindArg.ref (PhpInt Budget.asciiLimit))
    justAscii = PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpNamedCall "\\chr" [ bindArg.ref ] ]
    fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_charmajTomajEnum__phpurs_exact"
      [ bindArg.ref ]
  in
    { stmts: resArg.stmts <> bindArg.stmts
    , expr: PhpTernary inAscii justAscii fallback
    , nextId: bindArg.nextId
    }

translateCtorIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
translateCtorIntrinsic translate ctx nextId modName fnName args = case modName, fnName, args of
  "Data.Tuple", "Tuple", [ aArg, bArg ] | ctx.moduleName /= "Data_Tuple" ->
    Just (lowerCtor2 translate ctx nextId "\\Data\\Tuple\\Data_Tuple_Tuple" aArg bArg)
  "Data.List.Types", "Cons", [ aArg, bArg ] | ctx.moduleName /= "Data_List_Types" ->
    Just (lowerCtor2 translate ctx nextId "\\Data\\List\\Types\\Data_List_Types_Cons" aArg bArg)
  "Data.Maybe", "Just", [ aArg ] | ctx.moduleName /= "Data_Maybe" ->
    Just (lowerCtor1 translate ctx nextId "\\Data\\Maybe\\Data_Maybe_Just" aArg)
  "Data.Either", "Left", [ aArg ] | ctx.moduleName /= "Data_Either" ->
    Just (lowerCtor1 translate ctx nextId "\\Data\\Either\\Data_Either_Left" aArg)
  "Data.Either", "Right", [ aArg ] | ctx.moduleName /= "Data_Either" ->
    Just (lowerCtor1 translate ctx nextId "\\Data\\Either\\Data_Either_Right" aArg)
  _, _, _ -> Nothing

lowerCtor1 :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> TranslationResult
lowerCtor1 translate ctx nextId className aArg =
  let
    res = translateValue translate ctx nextId aArg
  in
    { stmts: res.stmts, expr: PhpNew className [ res.expr ], nextId: res.nextId }

lowerCtor2
  :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> TcoExpr -> TranslationResult
lowerCtor2 translate ctx nextId className aArg bArg =
  let
    res = translateValues translate ctx nextId [ aArg, bArg ]
  in
    { stmts: res.stmts, expr: PhpNew className res.exprs, nextId: res.nextId }

translateShowIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateShowIntrinsic translate ctx nextId fnName args
  | ctx.moduleName == "Data_Show" = Nothing
  | otherwise = case fnName, args of
      "showIntImpl", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts, expr: PhpUnaryOp "(string)" resArg.expr, nextId: resArg.nextId }
      "showStringImpl", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\json_encode" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "showCharImpl", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpBinOp "." (PhpBinOp "." (PhpString "'") resArg.expr) (PhpString "'")
            , nextId: resArg.nextId
            }
      _, _ -> Nothing

translateNonEmptyArrayIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateNonEmptyArrayIntrinsic translate ctx nextId fnName args
  | ctx.moduleName == "Data_Array_NonEmpty" = Nothing
  | otherwise = case fnName, args of
      "head", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpArrayIndex resArg.expr (PhpInt 0)
            , nextId: resArg.nextId
            }
      "toArray", [ arg ] -> Just (translateValue translate ctx nextId arg)
      "length", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\count" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      _, _ -> Nothing

translateIntIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateIntIntrinsic translate ctx nextId fnName args = case fnName, args of
  "toNumber", [ arg ] ->
    let
      resArg = translateValue translate ctx nextId arg
    in
      Just
        { stmts: resArg.stmts
        , expr: PhpNamedCall "\\floatval" [ resArg.expr ]
        , nextId: resArg.nextId
        }
  "fromString", [ arg ] | ctx.moduleName /= "Data_Int" ->
    let
      resArg = translateValue translate ctx nextId arg
    in
      Just
        { stmts: resArg.stmts
        , expr: PhpNamedCall "\\Data\\Int\\phpurs_int_from_string_10" [ resArg.expr ]
        , nextId: resArg.nextId
        }
  _, _ -> Nothing

translateNumberIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateNumberIntrinsic translate ctx nextId fnName args = case fnName, args of
  "fromString", [ arg ] | ctx.moduleName /= "Data_Number" ->
    let
      resArg = translateValue translate ctx nextId arg
    in
      Just
        { stmts: resArg.stmts
        , expr: PhpNamedCall "\\Data\\Number\\phpurs_number_from_string" [ resArg.expr ]
        , nextId: resArg.nextId
        }
  name, [ arg ] | Just phpFn <- unaryNumberBuiltin name ->
    let
      resArg = translateValue translate ctx nextId arg
    in
      Just { stmts: resArg.stmts, expr: PhpNamedCall phpFn [ resArg.expr ], nextId: resArg.nextId }
  name, [ a, b ] | Just phpFn <- binaryNumberBuiltin name ->
    let
      resA = translateValue translate ctx nextId a
      resB = translateValue translate ctx resA.nextId b
    in
      Just
        { stmts: resA.stmts <> resB.stmts
        , expr: PhpNamedCall phpFn [ resA.expr, resB.expr ]
        , nextId: resB.nextId
        }
  _, _ -> Nothing

unaryNumberBuiltin :: String -> Maybe String
unaryNumberBuiltin = case _ of
  "abs" -> Just "\\abs"
  "acos" -> Just "\\acos"
  "asin" -> Just "\\asin"
  "atan" -> Just "\\atan"
  "ceil" -> Just "\\ceil"
  "cos" -> Just "\\cos"
  "exp" -> Just "\\exp"
  "floor" -> Just "\\floor"
  "isFinite" -> Just "\\is_finite"
  "isNaN" -> Just "\\is_nan"
  "log" -> Just "\\log"
  "round" -> Just "\\round"
  "sin" -> Just "\\sin"
  "sqrt" -> Just "\\sqrt"
  "tan" -> Just "\\tan"
  _ -> Nothing

binaryNumberBuiltin :: String -> Maybe String
binaryNumberBuiltin = case _ of
  "atan2" -> Just "\\atan2"
  "pow" -> Just "\\pow"
  "remainder" -> Just "\\fmod"
  _ -> Nothing
