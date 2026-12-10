-- | `EffectBind` `Data.Maybe` deforestation for `Data.Array.ST`
-- | (`popImpl`, `shiftImpl`, `peekImpl`).
module Phpurs.CodeGen.Intrinsics.STArrayMaybe
  ( tryLowerSTMaybeBind
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, UnboxedMaybe(..))
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , bindUnboxedMaybe
  , effectBodyExpr
  , onlyUsesMaybeTagAndVal
  , translateValue
  )
import Phpurs.CodeGen.Intrinsics.STArrayOps (resolveSTArray)
import Phpurs.CodeGen.TcoHelpers (inBoundsCheck, isMaybeJust, isMaybeNothing, peelType)
import Phpurs.CodeGen.Types (isNonNullSTPeekElem)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

data STMaybeOp
  = OpPop TcoExpr
  | OpShift TcoExpr
  | OpPeek TcoExpr TcoExpr

type STMaybePrep =
  { stmts :: Array PhpExpr
  , unboxed :: UnboxedMaybe
  , valVar :: String
  , nextId :: Int
  }

tryLowerSTMaybeBind
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryLowerSTMaybeBind translate ctx nextId ident level val body = case matchSTMaybeOp val of
  Just op | onlyUsesMaybeTagAndVal true ident level body ->
    Just (lowerSTMaybeBind translate ctx nextId ident level val op body)
  _ -> Nothing

matchSTMaybeOp :: TcoExpr -> Maybe STMaybeOp
matchSTMaybeOp expr = case peelType expr of
  TcoExpr _ (UncurriedEffectApp fn args) -> case peelType fn, args of
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "popImpl"))),
    [ j, n, xs ]
      | isMaybeJust j && isMaybeNothing n -> Just (OpPop xs)
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "shiftImpl"))),
    [ j, n, xs ]
      | isMaybeJust j && isMaybeNothing n -> Just (OpShift xs)
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "peekImpl"))),
    [ j, n, i, xs ]
      | isMaybeJust j && isMaybeNothing n -> Just (OpPeek i xs)
    _, _ -> Nothing
  _ -> Nothing

lowerSTMaybeBind
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> STMaybeOp
  -> TcoExpr
  -> TranslationResult
lowerSTMaybeBind translate ctx nextId ident level val op body =
  let
    oldKey = localId ident level
    prep = case op of
      OpPop xs -> prepPopShift translate ctx nextId "\\array_pop" xs
      OpShift xs -> prepPopShift translate ctx nextId "\\array_shift" xs
      OpPeek iArg xs ->
        if isNonNullSTPeekElem ctx.knownDataAdts val xs then
          prepPeekNullable translate ctx nextId iArg xs
        else prepPeek translate ctx nextId iArg xs
    nextCtx = (bindUnboxedMaybe oldKey prep.unboxed prep.valVar ctx)
      { inEffectBlock = true
      , inEffectTail = true
      }
    resBody = translate nextCtx prep.nextId body
  in
    { stmts: prep.stmts <> resBody.stmts
    , expr: effectBodyExpr body resBody
    , nextId: resBody.nextId
    }

prepPeekNullable :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> STMaybePrep
prepPeekNullable translate ctx nextId iArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    arr = resolveSTArray translate ctx resI.nextId xs
    uid = arr.nextId
    valVar = "__st_v_" <> show uid
  in
    { stmts: resI.stmts <> arr.stmts
        <> [ PhpAssign valVar (PhpBinOp "??" (PhpArrayIndex arr.arrExpr resI.expr) PhpNull) ]
    , unboxed: NullableMaybe valVar
    , valVar
    , nextId: uid + 1
    }

prepPopShift
  :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> STMaybePrep
prepPopShift translate ctx nextId phpFn xs =
  let
    arr = resolveSTArray translate ctx nextId xs
    uid = arr.nextId
    okVar = "__st_ok_" <> show uid
    valVar = "__st_v_" <> show uid
  in
    { stmts: arr.stmts <>
        [ PhpAssign okVar (PhpBinOp ">" (PhpNamedCall "\\count" [ arr.arrExpr ]) (PhpInt 0))
        , PhpAssign valVar (PhpTernary (PhpVar okVar) (PhpNamedCall phpFn [ arr.arrExpr ]) PhpNull)
        ]
    , unboxed: FlaggedMaybe { flagVar: okVar, valVar }
    , valVar
    , nextId: uid + 1
    }

prepPeek :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> STMaybePrep
prepPeek translate ctx nextId iArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    arr = resolveSTArray translate ctx resI.nextId xs
    uid = arr.nextId
    iVar = "__st_i_" <> show uid
    okVar = "__st_ok_" <> show uid
    valVar = "__st_v_" <> show uid
    inBounds = inBoundsCheck (PhpVar iVar) arr.arrExpr
  in
    { stmts: resI.stmts <> arr.stmts <>
        [ PhpAssign iVar resI.expr
        , PhpAssign okVar inBounds
        , PhpAssign valVar
            (PhpTernary (PhpVar okVar) (PhpArrayIndex arr.arrExpr (PhpVar iVar)) PhpNull)
        ]
    , unboxed: FlaggedMaybe { flagVar: okVar, valVar }
    , valVar
    , nextId: uid + 1
    }
