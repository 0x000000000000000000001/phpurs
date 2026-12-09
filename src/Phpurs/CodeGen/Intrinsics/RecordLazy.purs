-- | Direct lowering for `Data.Lazy`, `Record.Unsafe`, and `Record.Builder`
-- | intrinsics.
module Phpurs.CodeGen.Intrinsics.RecordLazy
  ( translateLazyIntrinsic
  , translateRecordBuilderIntrinsic
  , translateRecordUnsafeIntrinsic
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , closureCaptures
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Intrinsics.Common (bindSimple, peelExpr)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Literal(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))

translateLazyIntrinsic
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
translateLazyIntrinsic translate ctx nextId fnName args = case fnName, args of
  "defer", [ arg ] -> Just (lowerLazyDefer translate ctx nextId arg)
  "force", argsArr | Just { head: arg, tail: extra } <- Array.uncons argsArr ->
    Just (lowerLazyForce translate ctx nextId arg extra)
  _, _ -> Nothing

lowerLazyDefer :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
lowerLazyDefer translate ctx nextId arg = case peelExpr arg of
  Abs params body
    | [ Tuple pId pLvl ] <- NEA.toArray params
    , totalUsagesOf (TcoLocal pId pLvl) (tcoAnalysisOf body) == 0 ->
        if isCheapLazyVal body then
          let
            resVal = translateValue translate ctx nextId body
          in
            { stmts: resVal.stmts
            , expr: PhpNamedCall "\\Data\\Lazy\\Phpurs_Lazy::of" [ resVal.expr ]
            , nextId: resVal.nextId
            }
        else
          let
            bodyCtx = (valueContext ctx) { loops = [], isTail = false, inEffectBlock = false }
            resBody = translate bodyCtx nextId body
            useVars = Array.nub (closureCaptures ctx body)
          in
            { stmts: []
            , expr: PhpNew "\\Data\\Lazy\\Phpurs_Lazy"
                [ PhpFunction useVars [] "" (resBody.stmts <> [ PhpReturn resBody.expr ]) ]
            , nextId: resBody.nextId
            }
  _ ->
    let
      resArg = translateValue translate ctx nextId arg
    in
      { stmts: resArg.stmts
      , expr: PhpNew "\\Data\\Lazy\\Phpurs_Lazy" [ resArg.expr ]
      , nextId: resArg.nextId
      }

lowerLazyForce
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Array TcoExpr -> TranslationResult
lowerLazyForce translate ctx nextId arg extra =
  let
    resArg = translateValue translate ctx nextId arg
    lzVar = "__lz_" <> show resArg.nextId
    forced = PhpTernary
      (PhpPropertyAccess (PhpVar lzVar) "done")
      (PhpPropertyAccess (PhpVar lzVar) "v")
      (PhpRaw ("($" <> lzVar <> ")->force()"))
  in
    if Array.null extra then
      { stmts: resArg.stmts <> [ PhpAssign lzVar resArg.expr ]
      , expr: forced
      , nextId: resArg.nextId + 1
      }
    else
      let
        resExtra = translateValues translate ctx (resArg.nextId + 1) extra
      in
        { stmts: resArg.stmts <> [ PhpAssign lzVar resArg.expr ] <> resExtra.stmts
        , expr: PhpCall forced resExtra.exprs
        , nextId: resExtra.nextId
        }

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
          Just
            { stmts: resK.stmts <> resR.stmts <> bk.stmts <> br.stmts
            , expr: PhpRaw
                ( "(\\is_object($" <> rv <> ") ? ($" <> rv <> "->{$" <> kv <> "} ?? null) : ($"
                    <> rv
                    <> "[$"
                    <> kv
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
    bk = bindSimple resR.nextId "__rb_k_" resK.expr
    br = bindSimple bk.nextId "__rb_r_" resR.expr
  in
    case bk.ref, br.ref of
      PhpString ks, PhpVar rv | isSimpleFieldName ks ->
        Just
          { stmts: resK.stmts <> resV.stmts <> resR.stmts <> bk.stmts <> br.stmts
              <>
                [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                    [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString ks)) resV.expr ]
                    [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) ks) resV.expr ]
                ]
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
    bk = bindSimple resR.nextId "__rb_k_" resK.expr
    br = bindSimple bk.nextId "__rb_r_" resR.expr
  in
    case bk.ref, br.ref of
      PhpString ks, PhpVar rv | isSimpleFieldName ks ->
        Just
          { stmts: resK.stmts <> resR.stmts <> bk.stmts <> br.stmts
              <>
                [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                    [ PhpRaw ("unset($" <> rv <> "[\"" <> ks <> "\"])") ]
                    [ PhpRaw ("unset($" <> rv <> "->{'" <> ks <> "'})") ]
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
        Just
          { stmts: resK1.stmts <> resK2.stmts <> resR.stmts <> br.stmts
              <>
                [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
                    [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString k2))
                        (PhpArrayIndex (PhpVar rv) (PhpString k1))
                    , PhpRaw ("unset($" <> rv <> "[\"" <> k1 <> "\"])")
                    ]
                    [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) k2)
                        (PhpPropertyAccess (PhpVar rv) k1)
                    , PhpRaw ("unset($" <> rv <> "->{'" <> k1 <> "'})")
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
lowerUnsafeModify translate ctx nextId keyArg fnArg recArg = case peelExpr fnArg of
  Abs params fnBody | [ Tuple pId pLvl ] <- NEA.toArray params ->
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
            bodyCtx = (valueContext ctx)
              { boundVars = Map.insert oldP curVar ctx.boundVars
              , scalarRecordVars = Map.delete oldP ctx.scalarRecordVars
              }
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
    <>
      [ PhpIf (PhpNamedCall "\\is_array" [ PhpVar rv ])
          [ PhpAssignExpr (PhpArrayIndex (PhpVar rv) (PhpString ks)) resBody.expr ]
          [ PhpAssignExpr (PhpPropertyAccess (PhpVar rv) ks) resBody.expr ]
      ]

isSimpleFieldName :: String -> Boolean
isSimpleFieldName s =
  s /= ""
    && not (String.contains (Pattern "'") s)
    && not (String.contains (Pattern "\"") s)
    && not (String.contains (Pattern "\\") s)
    && not (String.contains (Pattern "$") s)
    && not (String.contains (Pattern "\n") s)
    && not (String.contains (Pattern "\r") s)

isCheapLazyVal :: TcoExpr -> Boolean
isCheapLazyVal e = case peelExpr e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Local _ _ -> true
  Var _ -> true
  _ -> false
