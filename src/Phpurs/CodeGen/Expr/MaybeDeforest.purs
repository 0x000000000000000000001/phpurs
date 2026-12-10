-- | Deforest `Data.Maybe` let-bindings produced by `Data.Array.{index,indexImpl}`,
-- | `Data.String.CodeUnits` searches and `Data.Enum.charToEnum`.
module Phpurs.CodeGen.Expr.MaybeDeforest
  ( tryTranslateNullableMaybeLet
  ) where

import Prelude

import Data.Array.NonEmpty (toArray)
import Data.Maybe (Maybe(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, UnboxedMaybe(..))
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , bindUnboxedMaybe
  , onlyUsesMaybeTagAndVal
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.TcoHelpers
  ( exactGlobalFn
  , inBoundsCheck
  , isMaybeJust
  , isMaybeNothing
  , justClass
  , peelType
  )
import Phpurs.CodeGen.Types (isNonNullArrayElem)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)

type NullableCallSpec =
  { helper :: String
  , args :: Array TcoExpr
  , swapFirstTwo :: Boolean
  , prefix :: String
  , nonNegative :: Boolean
  }

-- | Deforest `let x = ... in body` for `Data.Array.{index, indexImpl}`,
-- | `Data.String.CodeUnits.{charAt, indexOf, indexOf', lastIndexOf, lastIndexOf'}`
-- | and `Data.Enum.charToEnum` when `x` is only inspected via
-- | `OpIsTag Data.Maybe.{Just,Nothing}` and `x.value0` without escaping or being
-- | captured by closures. Eliminates `new Data_Maybe_Just(...)` allocations.
tryTranslateNullableMaybeLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryTranslateNullableMaybeLet translate ctx nextId ident level val body =
  if not (onlyUsesMaybeTagAndVal ctx.inEffectBlock ident level body) then Nothing
  else case matchArrayIndex val of
    Just { xs, idx } | ctx.moduleName /= "Data_Array" ->
      Just (emitArrayIndexLet translate ctx nextId ident level val xs idx body)
    _ -> case matchCharToEnum val of
      Just cArg | ctx.moduleName /= "Data_Enum" ->
        Just (emitCharToEnumLet translate ctx nextId ident level cArg body)
      _ | ctx.moduleName == "Data_String_CodeUnits" -> Nothing
      _ -> map (emitNullableCallLet translate ctx nextId ident level body) (matchNullableCall val)

emitArrayIndexLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
emitArrayIndexLet translate ctx nextId ident level val xs idx body =
  let
    resXs = translateValue translate ctx nextId xs
    resI = translateValue translate ctx resXs.nextId idx
    uid = resI.nextId
    oldKey = localId ident level
  in
    if isNonNullArrayElem ctx.knownDataAdts val xs then
      let
        valVar = "__ai_v_" <> show uid
        nextCtx = bindUnboxedMaybe oldKey (NullableMaybe valVar) valVar ctx
        resBody = translate nextCtx (uid + 1) body
      in
        { stmts: resXs.stmts <> resI.stmts
            <> [ PhpAssign valVar (PhpBinOp "??" (PhpArrayIndex resXs.expr resI.expr) PhpNull) ]
            <> resBody.stmts
        , expr: resBody.expr
        , nextId: resBody.nextId
        }
    else
      emitFlaggedArrayIndexLet translate ctx oldKey uid resXs resI body

emitFlaggedArrayIndexLet
  :: Translate
  -> TranslationContext
  -> String
  -> Int
  -> TranslationResult
  -> TranslationResult
  -> TcoExpr
  -> TranslationResult
emitFlaggedArrayIndexLet translate ctx oldKey uid resXs resI body =
  let
    xsVar = "__ai_xs_" <> show uid
    iVar = "__ai_i_" <> show uid
    okVar = "__ai_ok_" <> show uid
    valVar = "__ai_v_" <> show uid
    nextCtx = bindUnboxedMaybe oldKey (FlaggedMaybe { flagVar: okVar, valVar }) valVar ctx
    resBody = translate nextCtx (uid + 1) body
    inBounds = inBoundsCheck (PhpVar iVar) (PhpVar xsVar)
    setupStmts =
      [ PhpAssign xsVar resXs.expr
      , PhpAssign iVar resI.expr
      , PhpAssign okVar inBounds
      , PhpAssign valVar
          (PhpTernary (PhpVar okVar) (PhpArrayIndex (PhpVar xsVar) (PhpVar iVar)) PhpNull)
      ]
  in
    { stmts: resXs.stmts <> resI.stmts <> setupStmts <> resBody.stmts
    , expr: resBody.expr
    , nextId: resBody.nextId
    }

matchArrayIndex :: TcoExpr -> Maybe { xs :: TcoExpr, idx :: TcoExpr }
matchArrayIndex e = case peelType e of
  TcoExpr _ (UncurriedApp fn [ justE, nothingE, xs, idx ])
    | TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array")) (Ident "indexImpl"))) <-
        peelType fn
    , isMaybeJust justE
    , isMaybeNothing nothingE -> Just { xs, idx }
  TcoExpr _ (App fn args)
    | TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Array")) (Ident "index"))) <- peelType fn
    , [ xs, idx ] <- toArray args -> Just { xs, idx }
  _ -> Nothing

emitCharToEnumLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
emitCharToEnumLet translate ctx nextId ident level cArg body =
  let
    resC = translateValue translate ctx nextId cArg
    uid = resC.nextId
    cVar = "__ce_c_" <> show uid
    chVar = "__ce_ch_" <> show uid
    fbVar = "__ce_fb_" <> show uid
    oldKey = localId ident level
    nextCtx = bindUnboxedMaybe oldKey (NullableMaybe chVar) chVar ctx
    resBody = translate nextCtx (uid + 1) body
    inAscii = PhpBinOp "&&" (PhpBinOp ">=" (PhpVar cVar) (PhpInt 0))
      (PhpBinOp "<" (PhpVar cVar) (PhpInt Budget.asciiLimit))
    decodeStmt = PhpIf inAscii
      [ PhpAssign chVar (PhpNamedCall "\\chr" [ PhpVar cVar ]) ]
      [ PhpAssign fbVar
          (PhpNamedCall (exactGlobalFn "Data.Enum" "charToEnum") [ PhpVar cVar ])
      , PhpAssign chVar
          ( PhpTernary
              (PhpInstanceOf (PhpVar fbVar) justClass)
              (PhpPropertyAccess (PhpVar fbVar) "value0")
              PhpNull
          )
      ]
  in
    { stmts: resC.stmts <> [ PhpAssign cVar resC.expr, decodeStmt ] <> resBody.stmts
    , expr: resBody.expr
    , nextId: resBody.nextId
    }

emitNullableCallLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> NullableCallSpec
  -> TranslationResult
emitNullableCallLet translate ctx nextId ident level body spec =
  let
    resArgs = translateValues translate ctx nextId spec.args
    callArgs =
      if spec.swapFirstTwo then case resArgs.exprs of
        [ a, b ] -> [ b, a ]
        other -> other
      else resArgs.exprs
    varName = spec.prefix <> show resArgs.nextId
    oldKey = localId ident level
    unboxed = if spec.nonNegative then NonNegMaybe varName else NullableMaybe varName
    nextCtx = bindUnboxedMaybe oldKey unboxed varName ctx
    resBody = translate nextCtx (resArgs.nextId + 1) body
  in
    { stmts: resArgs.stmts <> [ PhpAssign varName (PhpNamedCall spec.helper callArgs) ]
        <> resBody.stmts
    , expr: resBody.expr
    , nextId: resBody.nextId
    }

matchCharToEnum :: TcoExpr -> Maybe TcoExpr
matchCharToEnum e = case peelType e of
  TcoExpr _ (App fn args)
    | TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Enum")) (Ident "charToEnum"))) <-
        peelType fn
    , [ cArg ] <- toArray args -> Just cArg
  _ -> Nothing

matchNullableCall :: TcoExpr -> Maybe NullableCallSpec
matchNullableCall e = case peelType e of
  TcoExpr _ (App fn args) -> case peelType fn, toArray args of
    TcoExpr _ (Var (Qualified (Just (ModuleName "Data.String.CodeUnits")) (Ident name))), xs ->
      case name, xs of
        "charAt", [ iArg, sArg ] ->
          Just (nullableSpec "phpurs_cu_char_at" [ iArg, sArg ] true "__cu_ch_" false)
        "indexOf", [ patArg, sArg ] ->
          Just (nullableSpec "phpurs_cu_index_of" [ patArg, sArg ] false "__cu_io_" true)
        "indexOf'", [ patArg, startArg, sArg ] ->
          Just
            ( nullableSpec "phpurs_cu_index_of_at" [ patArg, startArg, sArg ] false "__cu_io_" true
            )
        "lastIndexOf", [ patArg, sArg ] ->
          Just (nullableSpec "phpurs_cu_last_index_of" [ patArg, sArg ] false "__cu_lio_" true)
        "lastIndexOf'", [ patArg, startArg, sArg ] ->
          Just
            ( nullableSpec "phpurs_cu_last_index_of_at" [ patArg, startArg, sArg ] false
                "__cu_lio_"
                true
            )
        _, _ -> Nothing
    _, _ -> Nothing
  _ -> Nothing

nullableSpec :: String -> Array TcoExpr -> Boolean -> String -> Boolean -> NullableCallSpec
nullableSpec helperName args swapFirstTwo prefix nonNegative =
  { helper: "\\Data\\String\\CodeUnits\\" <> helperName
  , args
  , swapFirstTwo
  , prefix
  , nonNegative
  }
