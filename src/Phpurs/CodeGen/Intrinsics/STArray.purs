-- | Dispatch for `Data.Array.ST` operations, `EffectBind` `Maybe`
-- | deforestation (`popImpl`, `shiftImpl`, `peekImpl`), and local non-escaping
-- | `STArray` unboxing into plain PHP arrays.
module Phpurs.CodeGen.Intrinsics.STArray
  ( translateSTArrayEffectIntrinsic
  , tryTranslateSTArrayEffectBind
  ) where

import Prelude

import Data.Array as Array
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, UnboxedMaybe(..))
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Types (isNonNullSTPeekElem)
import Phpurs.CodeGen.Intrinsics.STArrayEscape
  ( isMaybeJust
  , isMaybeNothing
  , onlyUnboxedSTArrayUses
  , onlyUsesMaybeTagAndVal
  , peelT
  )
import Phpurs.CodeGen.Intrinsics.STArrayOps
  ( lowerClone
  , lowerFreeze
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
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr, TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

-- | Lower `UncurriedEffectApp` calls targeting `Data.Array.ST.*Impl`.
translateSTArrayEffectIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateSTArrayEffectIntrinsic translate ctx nextId fn args
  | ctx.moduleName == "Data_Array_ST" = Nothing
  | otherwise = case peelT fn of
      Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident name)) ->
        dispatchSTOp translate ctx nextId name args
      _ -> Nothing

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
  | ctx.moduleName == "Data_Array_ST" = Nothing
  | totalUsagesOf (TcoLocal ident level) (tcoAnalysisOf body) == 0 =
      tryLowerDiscardedSTOp translate ctx nextId val body
  | otherwise =
      case matchSTAlloc val of
        Just alloc -> Just (lowerSTAllocBind translate ctx nextId ident level alloc body)
        Nothing ->
          case matchSTMaybeOp val of
            Just op | onlyUsesMaybeTagAndVal ident level body ->
              Just (lowerSTMaybeBind translate ctx nextId ident level val op body)
            _ -> Nothing

tryLowerDiscardedSTOp
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> Maybe TranslationResult
tryLowerDiscardedSTOp translate ctx nextId val body = case peelT val of
  UncurriedEffectApp fn args -> case peelT fn, args of
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pushImpl")), [ vArg, xs ] ->
      Just (finishDiscarded translate ctx (lowerPush translate ctx nextId false vArg xs) body)
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pushAllImpl")), [ asArg, xs ] ->
      Just (finishDiscarded translate ctx (lowerPushAll translate ctx nextId false asArg xs) body)
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pokeImpl")), [ iArg, vArg, xs ] ->
      Just (finishDiscarded translate ctx (lowerPoke translate ctx nextId false iArg vArg xs) body)
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "popImpl")), [ j, n, xs ]
      | isMaybeJust j && isMaybeNothing n ->
          Just
            ( finishDiscarded translate ctx
                (lowerDiscardPopShift translate ctx nextId "\\array_pop" xs)
                body
            )
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "shiftImpl")), [ j, n, xs ]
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
    bodyExpr =
      if endsWithGoto resBody.stmts then resBody.expr else executeIfOpaque body resBody.expr
  in
    { stmts: resVal.stmts <> extra <> resBody.stmts, expr: bodyExpr, nextId: resBody.nextId }

data STAlloc
  = AllocNew
  | AllocThaw TcoExpr
  | AllocClone TcoExpr

matchSTAlloc :: TcoExpr -> Maybe STAlloc
matchSTAlloc expr = case peelT expr of
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "new")) -> Just AllocNew
  UncurriedEffectApp fn [ src ] -> case peelT fn of
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "thawImpl")) -> Just (AllocThaw src)
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "unsafeThawImpl")) ->
      Just (AllocThaw src)
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "cloneImpl")) -> Just (AllocClone src)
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
    nextCtx = ctx
      { boundVars = Map.insert oldKey varName ctx.boundVars
      , unboxedSTArrays =
          if canUnbox then Map.insert oldKey varName ctx.unboxedSTArrays
          else Map.delete oldKey ctx.unboxedSTArrays
      , nullableMaybeVars = Map.delete oldKey ctx.nullableMaybeVars
      , scalarRecordVars = Map.delete oldKey ctx.scalarRecordVars
      , inEffectBlock = true
      , inEffectTail = true
      }
    resBody = translate nextCtx (uid + 1) body
    bodyExpr =
      if endsWithGoto resBody.stmts then resBody.expr else executeIfOpaque body resBody.expr
  in
    { stmts: initRes.stmts <> [ PhpAssign varName initExpr ] <> resBody.stmts
    , expr: bodyExpr
    , nextId: resBody.nextId
    }

data STMaybeOp
  = OpPop TcoExpr
  | OpShift TcoExpr
  | OpPeek TcoExpr TcoExpr

matchSTMaybeOp :: TcoExpr -> Maybe STMaybeOp
matchSTMaybeOp expr = case peelT expr of
  UncurriedEffectApp fn args -> case peelT fn, args of
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "popImpl")), [ j, n, xs ]
      | isMaybeJust j && isMaybeNothing n -> Just (OpPop xs)
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "shiftImpl")), [ j, n, xs ]
      | isMaybeJust j && isMaybeNothing n -> Just (OpShift xs)
    Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "peekImpl")), [ j, n, i, xs ]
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
    nextCtx = ctx
      { nullableMaybeVars = Map.insert oldKey prep.unboxed ctx.nullableMaybeVars
      , scalarRecordVars =
          Map.insert oldKey (Map.insert "value0" prep.valVar Map.empty) ctx.scalarRecordVars
      , unboxedSTArrays = Map.delete oldKey ctx.unboxedSTArrays
      , inEffectBlock = true
      , inEffectTail = true
      }
    resBody = translate nextCtx prep.nextId body
    bodyExpr =
      if endsWithGoto resBody.stmts then resBody.expr else executeIfOpaque body resBody.expr
  in
    { stmts: prep.stmts <> resBody.stmts, expr: bodyExpr, nextId: resBody.nextId }

type STMaybePrep =
  { stmts :: Array PhpExpr
  , unboxed :: UnboxedMaybe
  , valVar :: String
  , nextId :: Int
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
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> TcoExpr
  -> STMaybePrep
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

prepPeek
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> STMaybePrep
prepPeek translate ctx nextId iArg xs =
  let
    resI = translateValue translate ctx nextId iArg
    arr = resolveSTArray translate ctx resI.nextId xs
    uid = arr.nextId
    iVar = "__st_i_" <> show uid
    okVar = "__st_ok_" <> show uid
    valVar = "__st_v_" <> show uid
    inBounds = PhpBinOp "&&"
      (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
      (PhpBinOp "<" (PhpVar iVar) (PhpNamedCall "\\count" [ arr.arrExpr ]))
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

endsWithGoto :: Array PhpExpr -> Boolean
endsWithGoto stmts = case Array.last stmts of
  Just (PhpGoto _) -> true
  _ -> false
