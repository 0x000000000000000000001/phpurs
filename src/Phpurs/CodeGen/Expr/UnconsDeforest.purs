-- | Deforest `Data.String.CodeUnits.uncons` let-bindings into scalar locals
-- | when only `head`/`tail` are consumed on the `Just` branch.
module Phpurs.CodeGen.Expr.UnconsDeforest
  ( tryTranslateUnconsLet
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Foldable (all, foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, shadowLocalVar)
import Phpurs.CodeGen.Effects (isEffectNode)
import Phpurs.CodeGen.Expr.Support (Translate, effectArmExpr, totalUsagesOf, translateValue)
import Phpurs.CodeGen.TcoHelpers (exactGlobalFn, peelType)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

-- | Deforest `let x = Data.String.CodeUnits.uncons s in case x of Nothing -> ...; Just { head, tail } -> ...`
-- | when `x` is only consumed via `x.value0.head` / `x.value0.tail`, avoiding both
-- | `Just` and `{ head, tail }` stdClass allocations on the ASCII fast path while
-- | preserving full UTF-16 code-unit fallback for non-ASCII leading bytes.
tryTranslateUnconsLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryTranslateUnconsLet translate ctx nextId ident level val body
  | ctx.moduleName == "Data_String_CodeUnits" = Nothing
  | otherwise = do
      sArg <- matchCodeUnitsUncons val
      { nothingBody, justBody } <- matchUnconsBranch level body
      if
        totalUsagesOf (TcoLocal ident level) (tcoAnalysisOf nothingBody) == 0
          && onlyUsesUnconsHeadTail ctx.inEffectBlock ident level justBody then
        Just (emitUnconsLet translate ctx nextId ident level sArg nothingBody justBody)
      else Nothing

emitUnconsLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
emitUnconsLet translate ctx nextId ident level sArg nothingBody justBody =
  let
    resS = translateValue translate ctx nextId sArg
    uid = resS.nextId
    sVar = "__uc_s_" <> show uid
    hVar = "__uc_h_" <> show uid
    tVar = "__uc_t_" <> show uid
    fbVar = "__uc_fb_" <> show uid
    resVar = "__t" <> show uid
    baseKey = localId ident level
    oldKey = baseKey <> ".value0"
    fieldMap = Map.insert "head" hVar (Map.insert "tail" tVar Map.empty)
    shadowed = shadowLocalVar baseKey ctx
    justCtx = shadowed { scalarRecordVars = Map.insert oldKey fieldMap shadowed.scalarRecordVars }
    resNothing = translate ctx (uid + 1) nothingBody
    resJust = translate justCtx resNothing.nextId justBody
    nothingExpr = effectArmExpr ctx nothingBody resNothing
    justExpr = effectArmExpr justCtx justBody resJust
    asciiDecode = buildUnconsAsciiDecode sVar hVar tVar fbVar
    nothingStmts = resNothing.stmts <> [ PhpAssign resVar nothingExpr ]
    justStmts = asciiDecode <> resJust.stmts <> [ PhpAssign resVar justExpr ]
  in
    { stmts: resS.stmts
        <>
          [ PhpAssign sVar resS.expr
          , PhpAssign resVar PhpNull
          , PhpIf (PhpBinOp "===" (PhpVar sVar) (PhpString "")) nothingStmts justStmts
          ]
    , expr: PhpVar resVar
    , nextId: resJust.nextId
    }

buildUnconsAsciiDecode :: String -> String -> String -> String -> Array PhpExpr
buildUnconsAsciiDecode sVar hVar tVar fbVar =
  [ PhpIf
      ( PhpBinOp "<"
          (PhpNamedCall "\\ord" [ PhpArrayIndex (PhpVar sVar) (PhpInt 0) ])
          (PhpInt Budget.asciiLimit)
      )
      [ PhpAssign hVar (PhpArrayIndex (PhpVar sVar) (PhpInt 0))
      , PhpAssign tVar (PhpNamedCall "\\substr" [ PhpVar sVar, PhpInt 1 ])
      ]
      [ PhpAssign fbVar
          (PhpNamedCall (exactGlobalFn "Data.String.CodeUnits" "uncons") [ PhpVar sVar ])
      , PhpAssign hVar (PhpRecordAccess (PhpPropertyAccess (PhpVar fbVar) "value0") "head")
      , PhpAssign tVar (PhpRecordAccess (PhpPropertyAccess (PhpVar fbVar) "value0") "tail")
      ]
  ]

matchCodeUnitsUncons :: TcoExpr -> Maybe TcoExpr
matchCodeUnitsUncons e = case peelType e of
  TcoExpr _ (App fn args)
    | TcoExpr _ (Var (Qualified (Just (ModuleName "Data.String.CodeUnits")) (Ident "uncons"))) <-
        peelType fn
    , [ sArg ] <- toArray args -> Just sArg
  _ -> Nothing

isLocalMaybeTag :: Level -> String -> TcoExpr -> Boolean
isLocalMaybeTag level tagName e = case peelType e of
  TcoExpr _ (PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Maybe")) (Ident n))) subj))
    | n == tagName
    , TcoExpr _ (Local _ l) <- peelType subj
    , l == level -> true
  _ -> false

matchUnconsBranch :: Level -> TcoExpr -> Maybe { nothingBody :: TcoExpr, justBody :: TcoExpr }
matchUnconsBranch level e = case peelType e of
  TcoExpr _ (Branch pairs def) -> case toArray pairs of
    [ Pair c1 b1, Pair c2 b2 ] | TcoExpr _ (Fail _) <- peelType def ->
      if isLocalMaybeTag level "Nothing" c1 && isLocalMaybeTag level "Just" c2 then
        Just { nothingBody: b1, justBody: b2 }
      else if isLocalMaybeTag level "Just" c1 && isLocalMaybeTag level "Nothing" c2 then
        Just { nothingBody: b2, justBody: b1 }
      else Nothing
    [ Pair c1 b1 ] ->
      if isLocalMaybeTag level "Just" c1 then Just { nothingBody: def, justBody: b1 }
      else if isLocalMaybeTag level "Nothing" c1 then Just { nothingBody: b1, justBody: def }
      else Nothing
    _ -> Nothing
  _ -> Nothing

onlyUsesUnconsHeadTail :: Boolean -> Maybe Ident -> Level -> TcoExpr -> Boolean
onlyUsesUnconsHeadTail inEff0 ident target = go inEff0
  where
  go inEff expr@(TcoExpr _ syntax)
    | not inEff && isEffectNode expr = unusedIn expr
    | otherwise = case syntax of
        Typed _ inner -> go inEff inner
        TypeApp inner _ -> go inEff inner
        Accessor inner (GetProp prop)
          | prop == "head" || prop == "tail"
          , TcoExpr _ (Accessor subj (GetCtorField _ _ _ _ "value0" 0)) <- peelType inner
          , TcoExpr _ (Local _ l) <- peelType subj
          , l == target -> true
        Local _ l -> l /= target
        Let _ l v b -> go false v && (l == target || go inEff b)
        EffectBind _ l v b -> go true v && (l == target || go true b)
        Branch pairs def ->
          all (\(Pair c b) -> go false c && go inEff b) (toArray pairs) && go inEff def
        Abs params b ->
          Array.any (\(Tuple _ l) -> l == target) (toArray params) || unusedIn b
        UncurriedAbs params b ->
          Array.any (\(Tuple _ l) -> l == target) params || unusedIn b
        UncurriedEffectAbs params b ->
          Array.any (\(Tuple _ l) -> l == target) params || unusedIn b
        EffectDefer b -> unusedIn b
        LetRec l binds b ->
          l == target || (all (\(Tuple _ v) -> unusedIn v) (toArray binds) && go inEff b)
        other -> foldl (\acc child -> acc && go false child) true other

  unusedIn e = totalUsagesOf (TcoLocal ident target) (tcoAnalysisOf e) == 0
