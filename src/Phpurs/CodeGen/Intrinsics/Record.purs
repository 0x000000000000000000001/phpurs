-- | Direct lowering for `Record.Unsafe` and `Record.Builder` intrinsics.
module Phpurs.CodeGen.Intrinsics.Record
  ( translateRecordBuilderIntrinsic
  , translateRecordUnsafeIntrinsic
  ) where

import Prelude

import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, bindLocalVar, valueContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Intrinsics.Common (bindSimple)
import Phpurs.CodeGen.TcoHelpers (peelType)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Names (safeName)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translateRecordUnsafeIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateRecordUnsafeIntrinsic translate ctx nextId fnName args = case fnName, args of
  "unsafeGet", [ keyArg, recArg ] ->
    let
      resK = translateValue translate ctx nextId keyArg
      resR = translateValue translate ctx resK.nextId recArg
      bk = bindSimple resR.nextId "__rug_k_" resK.expr
      br = bindSimple bk.nextId "__rug_r_" resR.expr
    in
      case bk.ref, br.ref of
        PhpString ks, _ ->
          Just
            { stmts: resK.stmts <> resR.stmts <> bk.stmts <> br.stmts
            , expr: PhpTernary
                (PhpNamedCall "\\is_object" [ br.ref ])
                (PhpBinOp "??" (PhpPropertyAccess br.ref ks) PhpNull)
                (PhpBinOp "??" (PhpArrayIndex br.ref (PhpString ks)) PhpNull)
            , nextId: br.nextId
            }
        PhpVar kv, PhpVar rv ->
          let
            sRv = safeName rv
            sKv = safeName kv
          in
            Just
              { stmts: resK.stmts <> resR.stmts <> bk.stmts <> br.stmts
              -- Dynamic property name `$r->{$k}` has no dedicated `PhpAst` form.
              , expr: PhpRaw
                  ( "(\\is_object($" <> sRv <> ") ? ($" <> sRv <> "->{$" <> sKv <> "} ?? null) : ($"
                      <> sRv
                      <> "[$"
                      <> sKv
                      <> "] ?? null))"
                  )
              , nextId: br.nextId
              }
        _, _ -> Nothing
  _, _ -> Nothing

translateRecordBuilderIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateRecordBuilderIntrinsic translate ctx nextId fnName args = case fnName, args of
  "copyRecord", [ recArg ] -> Just (lowerCopyRecord translate ctx nextId recArg)
  "unsafeInsert", [ keyArg, valArg, recArg ] ->
    lowerUnsafeInsert translate ctx nextId keyArg valArg recArg
  "unsafeDelete", [ keyArg, recArg ] -> lowerUnsafeDelete translate ctx nextId keyArg recArg
  "unsafeRename", [ k1Arg, k2Arg, recArg ] ->
    lowerUnsafeRename translate ctx nextId k1Arg k2Arg recArg
  "unsafeModify", [ keyArg, fnArg, recArg ] ->
    lowerUnsafeModify translate ctx nextId keyArg fnArg recArg
  _, _ -> Nothing

lowerCopyRecord :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerCopyRecord translate ctx nextId recArg =
  let
    resR = translateValue translate ctx nextId recArg
    br = bindSimple resR.nextId "__rb_c_" resR.expr
  in
    { stmts: resR.stmts <> br.stmts
    , expr: PhpTernary (PhpNamedCall "\\is_object" [ br.ref ]) (PhpClone br.ref) br.ref
    , nextId: br.nextId
    }

lowerUnsafeInsert
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
lowerUnsafeInsert translate ctx nextId keyArg valArg recArg =
  let
    resK = translateValue translate ctx nextId keyArg
    resV = translateValue translate ctx resK.nextId valArg
    resR = translateValue translate ctx resV.nextId recArg
    br = bindSimple resR.nextId "__rb_r_" resR.expr
  in
    case resK.expr, br.ref of
      PhpString ks, PhpVar rv | isSimpleFieldName ks ->
        Just
          { stmts: resK.stmts <> resV.stmts <> resR.stmts <> br.stmts
              <> [ assignRecordField rv ks resV.expr ]
          , expr: PhpVar rv
          , nextId: br.nextId
          }
      _, _ -> Nothing

lowerUnsafeDelete
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> Maybe TranslationResult
lowerUnsafeDelete translate ctx nextId keyArg recArg =
  let
    resK = translateValue translate ctx nextId keyArg
    resR = translateValue translate ctx resK.nextId recArg
    br = bindSimple resR.nextId "__rb_r_" resR.expr
  in
    case resK.expr, br.ref of
      PhpString ks, PhpVar rv | isSimpleFieldName ks ->
        let
          sRv = safeName rv
        in
          Just
            { stmts: resK.stmts <> resR.stmts <> br.stmts
                <>
                  [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                      -- `PhpUnset` targets a bare variable; field/index unset uses `PhpRaw`.
                      [ PhpRaw ("unset($" <> sRv <> "[\"" <> ks <> "\"])") ]
                      [ PhpRaw ("unset($" <> sRv <> "->{'" <> ks <> "'})") ]
                  ]
            , expr: PhpVar rv
            , nextId: br.nextId
            }
      _, _ -> Nothing

lowerUnsafeRename
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
lowerUnsafeRename translate ctx nextId k1Arg k2Arg recArg =
  let
    resK1 = translateValue translate ctx nextId k1Arg
    resK2 = translateValue translate ctx resK1.nextId k2Arg
    resR = translateValue translate ctx resK2.nextId recArg
    br = bindSimple resR.nextId "__rb_r_" resR.expr
  in
    case resK1.expr, resK2.expr, br.ref of
      PhpString k1, PhpString k2, PhpVar rv | isSimpleFieldName k1 && isSimpleFieldName k2 ->
        let
          sRv = safeName rv
        in
          Just
            { stmts: resK1.stmts <> resK2.stmts <> resR.stmts <> br.stmts
                <>
                  [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                      [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString k2))
                          (PhpArrayIndex (PhpVar rv) (PhpString k1))
                      , PhpRaw ("unset($" <> sRv <> "[\"" <> k1 <> "\"])")
                      ]
                      [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) k2)
                          (PhpPropertyAccess (PhpVar rv) k1)
                      , PhpRaw ("unset($" <> sRv <> "->{'" <> k1 <> "'})")
                      ]
                  ]
            , expr: PhpVar rv
            , nextId: br.nextId
            }
      _, _, _ -> Nothing

lowerUnsafeModify
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
lowerUnsafeModify translate ctx nextId keyArg fnArg recArg = case peelType fnArg of
  TcoExpr _ (Abs params fnBody) | [ Tuple pId pLvl ] <- NEA.toArray params ->
    let
      resK = translateValue translate ctx nextId keyArg
      resR = translateValue translate ctx resK.nextId recArg
      br = bindSimple resR.nextId "__rb_r_" resR.expr
    in
      case resK.expr, br.ref of
        PhpString ks, PhpVar rv | isSimpleFieldName ks ->
          let
            oldP = localId pId pLvl
            curVar = "__rb_v_" <> show br.nextId
            bodyCtx = bindLocalVar oldP curVar (valueContext ctx)
            resBody = translateValue translate bodyCtx (br.nextId + 1) fnBody
          in
            Just
              { stmts: resK.stmts <> resR.stmts <> br.stmts
                  <> emitModifyField rv ks curVar resBody
              , expr: PhpVar rv
              , nextId: resBody.nextId
              }
        _, _ -> Nothing
  _ -> Nothing

emitModifyField :: String -> String -> String -> TranslationResult -> Array PhpExpr
emitModifyField rv ks curVar resBody =
  [ PhpAssign curVar
      ( PhpTernary (PhpNamedCall "\\is_array" [ PhpVar rv ])
          (PhpArrayIndex (PhpVar rv) (PhpString ks))
          (PhpPropertyAccess (PhpVar rv) ks)
      )
  ]
    <> resBody.stmts
    <> [ assignRecordField rv ks resBody.expr ]

assignRecordField :: String -> String -> PhpExpr -> PhpExpr
assignRecordField rv ks valExpr =
  PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
    [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString ks)) valExpr ]
    [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) ks) valExpr ]

isSimpleFieldName :: String -> Boolean
isSimpleFieldName s =
  s /= ""
    && not (String.contains (Pattern "'") s)
    && not (String.contains (Pattern "\"") s)
    && not (String.contains (Pattern "\\") s)
    && not (String.contains (Pattern "$") s)
    && not (String.contains (Pattern "\n") s)
    && not (String.contains (Pattern "\r") s)
