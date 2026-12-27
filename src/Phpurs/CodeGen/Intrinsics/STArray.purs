-- | Dispatch for `Data.Array.ST` operations, discarded mutator lowering, and
-- | local non-escaping `STArray` unboxing into plain PHP arrays.
module Phpurs.CodeGen.Intrinsics.STArray
  ( translateSTArrayEffectIntrinsic
  , tryTranslateSTArrayEffectBind
  ) where

import Prelude

import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, bindLocalVar)
import Phpurs.CodeGen.Expr.Support (Translate, effectBodyExpr, totalUsagesOf, translateValue)
import Phpurs.CodeGen.Intrinsics.STArrayEscape (onlyUnboxedSTArrayUses)
import Phpurs.CodeGen.Intrinsics.STArrayMaybe (tryLowerSTMaybeBind)
import Phpurs.CodeGen.Intrinsics.STArrayOps
  ( lowerClone
  , lowerFreeze
  , lowerPartialPeek
  , lowerPartialPoke
  , lowerPeekBoxed
  , lowerPoke
  , lowerPopOrShiftBoxed
  , lowerPush
  , lowerPushAll
  , lowerSplice
  , lowerThaw
  , lowerUnshiftAll
  , resolveSTArray
  )
import Phpurs.CodeGen.TcoHelpers (isMaybeJust, isMaybeNothing, peelType)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

-- | Lower `UncurriedEffectApp` calls targeting `Data.Array.ST.*Impl` and
-- | `Data.Array.ST.Partial.{peekImpl, pokeImpl}`.
translateSTArrayEffectIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateSTArrayEffectIntrinsic translate ctx nextId fn args
  | ctx.moduleName == "Data_Array_ST" || ctx.moduleName == "Data_Array_ST_Partial" = Nothing
  | otherwise = case peelType fn of
      TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident name))) ->
        dispatchSTOp translate ctx nextId name args
      TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST.Partial")) (Ident name))) ->
        dispatchSTPartialOp translate ctx nextId name args
      _ -> Nothing

dispatchSTPartialOp
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchSTPartialOp translate ctx nextId name args = case name, args of
  "peekImpl", [ iArg, xs ] ->
    Just (lowerPartialPeek translate ctx nextId iArg xs)
  "pokeImpl", [ iArg, valArg, xs ] ->
    Just (lowerPartialPoke translate ctx nextId true iArg valArg xs)
  _, _ -> Nothing

dispatchSTOp
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchSTOp translate ctx nextId name args = case name, args of
  "peekImpl", [ justE, nothingE, iArg, xs ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        Just (lowerPeekBoxed translate ctx nextId iArg xs)
  "pokeImpl", [ iArg, valArg, xs ] ->
    Just (lowerPoke translate ctx nextId true iArg valArg xs)
  "pushImpl", [ valArg, xs ] ->
    Just (lowerPush translate ctx nextId true valArg xs)
  "pushAllImpl", [ asArg, xs ] ->
    Just (lowerPushAll translate ctx nextId true asArg xs)
  "popImpl", [ justE, nothingE, xs ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        Just (lowerPopOrShiftBoxed translate ctx nextId "\\array_pop" xs)
  "shiftImpl", [ justE, nothingE, xs ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        Just (lowerPopOrShiftBoxed translate ctx nextId "\\array_shift" xs)
  "unshiftAllImpl", [ asArg, xs ] ->
    Just (lowerUnshiftAll translate ctx nextId asArg xs)
  "spliceImpl", [ iArg, nArg, bsArg, xs ] ->
    Just (lowerSplice translate ctx nextId iArg nArg bsArg xs)
  "lengthImpl", [ xs ] ->
    let
      arr = resolveSTArray translate ctx nextId xs
    in
      Just { stmts: arr.stmts, expr: PhpNamedCall "\\count" [ arr.arrExpr ], nextId: arr.nextId }
  "unsafeFreezeImpl", [ xs ] -> Just (lowerFreeze translate ctx nextId xs)
  "freezeImpl", [ xs ] -> Just (lowerFreeze translate ctx nextId xs)
  "thawImpl", [ xs ] -> Just (lowerThaw translate ctx nextId xs)
  "unsafeThawImpl", [ xs ] -> Just (lowerThaw translate ctx nextId xs)
  "cloneImpl", [ xs ] -> Just (lowerClone translate ctx nextId xs)
  _, _ -> Nothing

-- | Lower `EffectBind` for discarded `STArray` mutators, local `STArray`
-- | creation (unboxed when non-escaping), and deforested `Maybe` reads/pops.
tryTranslateSTArrayEffectBind
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryTranslateSTArrayEffectBind translate ctx nextId ident level val body
  | ctx.moduleName == "Data_Array_ST" || ctx.moduleName == "Data_Array_ST_Partial" = Nothing
  | totalUsagesOf (TcoLocal ident level) (tcoAnalysisOf body) == 0 =
      tryLowerDiscardedSTOp translate ctx nextId val body
  | otherwise = case matchSTAlloc val of
      Just alloc -> Just (lowerSTAllocBind translate ctx nextId ident level alloc body)
      Nothing -> tryLowerSTMaybeBind translate ctx nextId ident level val body

tryLowerDiscardedSTOp
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> Maybe TranslationResult
tryLowerDiscardedSTOp translate ctx nextId val body = case peelType val of
  TcoExpr _ (UncurriedEffectApp fn args) -> case peelType fn, args of
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pushImpl"))),
    [ vArg, xs ] ->
      Just (finishDiscarded translate ctx (lowerPush translate ctx nextId false vArg xs) body)
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pushAllImpl"))),
    [ asArg, xs ] ->
      Just (finishDiscarded translate ctx (lowerPushAll translate ctx nextId false asArg xs) body)
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pokeImpl"))),
    [ iArg, vArg, xs ] ->
      Just (finishDiscarded translate ctx (lowerPoke translate ctx nextId false iArg vArg xs) body)
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST.Partial")) (Ident "pokeImpl"))),
    [ iArg, vArg, xs ] ->
      Just
        ( finishDiscarded translate ctx (lowerPartialPoke translate ctx nextId false iArg vArg xs)
            body
        )
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "popImpl"))),
    [ j, n, xs ]
      | isMaybeJust j && isMaybeNothing n ->
          Just
            ( finishDiscarded translate ctx
                (lowerDiscardPopShift translate ctx nextId "\\array_pop" xs)
                body
            )
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "shiftImpl"))),
    [ j, n, xs ]
      | isMaybeJust j && isMaybeNothing n ->
          Just
            ( finishDiscarded translate ctx
                (lowerDiscardPopShift translate ctx nextId "\\array_shift" xs)
                body
            )
    _, _ -> Nothing
  _ -> Nothing

lowerDiscardPopShift
  :: Translate -> TranslationContext -> Int -> String -> TcoExpr -> TranslationResult
lowerDiscardPopShift translate ctx nextId phpFn xs =
  let
    arr = resolveSTArray translate ctx nextId xs
  in
    { stmts: arr.stmts <>
        [ PhpIf (PhpBinOp ">" (PhpNamedCall "\\count" [ arr.arrExpr ]) (PhpInt 0))
            [ PhpNamedCall phpFn [ arr.arrExpr ] ]
            []
        ]
    , expr: PhpNull
    , nextId: arr.nextId
    }

finishDiscarded
  :: Translate -> TranslationContext -> TranslationResult -> TcoExpr -> TranslationResult
finishDiscarded translate ctx resVal body =
  let
    extra = case resVal.expr of
      PhpNull -> []
      other -> [ other ]
    resBody = translate (ctx { inEffectBlock = true, inEffectTail = true }) resVal.nextId body
  in
    { stmts: resVal.stmts <> extra <> resBody.stmts
    , expr: effectBodyExpr body resBody
    , nextId: resBody.nextId
    }

data STAlloc
  = AllocNew
  | AllocThaw TcoExpr
  | AllocClone TcoExpr

matchSTAlloc :: TcoExpr -> Maybe STAlloc
matchSTAlloc expr = case peelType expr of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "new"))) -> Just AllocNew
  TcoExpr _ (UncurriedEffectApp fn [ src ]) -> case peelType fn of
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "thawImpl"))) ->
      Just (AllocThaw src)
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "unsafeThawImpl"))) ->
      Just (AllocThaw src)
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "cloneImpl"))) ->
      Just (AllocClone src)
    _ -> Nothing
  _ -> Nothing

lowerSTAllocBind
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> STAlloc
  -> TcoExpr
  -> TranslationResult
lowerSTAllocBind translate ctx nextId ident level alloc body =
  let
    initRes = case alloc of
      AllocNew -> { stmts: [], expr: PhpArray [], nextId }
      AllocThaw src -> translateValue translate ctx nextId src
      AllocClone src ->
        let
          arr = resolveSTArray translate ctx nextId src
        in
          { stmts: arr.stmts, expr: arr.arrExpr, nextId: arr.nextId }
    oldKey = localId ident level
    uid = initRes.nextId
    canUnbox = onlyUnboxedSTArrayUses ident level body
    varName = if canUnbox then "__st_u_" <> show uid else oldKey <> "_" <> show uid
    initExpr =
      if canUnbox then initRes.expr
      else PhpAssocArray [ { key: "value", value: initRes.expr } ]
    bound = bindLocalVar oldKey varName ctx
    nextCtx = bound
      { unboxedSTArrays =
          if canUnbox then Map.insert oldKey varName bound.unboxedSTArrays
          else bound.unboxedSTArrays
      , inEffectBlock = true
      , inEffectTail = true
      }
    resBody = translate nextCtx (uid + 1) body
  in
    { stmts: initRes.stmts <> [ PhpAssign varName initExpr ] <> resBody.stmts
    , expr: effectBodyExpr body resBody
    , nextId: resBody.nextId
    }
