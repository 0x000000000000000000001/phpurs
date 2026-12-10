-- | Pure helpers, deforest/effect utilities and the shared operand walker for
-- | expression translation.
module Phpurs.CodeGen.Expr.Support
  ( Translate
  , bindUnboxedMaybe
  , captureVariable
  , closureCaptures
  , effectArmExpr
  , effectBodyExpr
  , endsWithGoto
  , isSimpleBindingValue
  , onlyUsesMaybeTagAndVal
  , peelLocalName
  , renameLocal
  , totalUsagesOf
  , translateValue
  , translateValues
  , wrapInStmts
  ) where

import Prelude

import Control.Monad.ST as ST
import Control.Monad.ST.Ref as STRef
import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Array.ST as STArray
import Data.Foldable (all, foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context
  ( TranslatedValues
  , TranslationContext
  , TranslationResult
  , UnboxedMaybe
  , shadowLocalVar
  , valueContext
  )
import Phpurs.CodeGen.Effects (executeIfOpaque, isBranchOrFail, isEffectNode)
import Phpurs.CodeGen.TcoHelpers (peelType)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.FreeVars (freeVars)
import PureScript.Backend.Optimizer.Codegen.Tco
  ( TcoAnalysis(..)
  , TcoExpr(..)
  , TcoRef(..)
  , TcoUsage(..)
  , tcoAnalysisOf
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

type Translate = TranslationContext -> Int -> TcoExpr -> TranslationResult

translateValue :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateValue translate ctx = translate (valueContext ctx)

translateValues :: Translate -> TranslationContext -> Int -> Array TcoExpr -> TranslatedValues
translateValues translate ctx nextId values = ST.run do
  stmts <- STArray.new
  exprs <- STArray.new
  counter <- STRef.new nextId
  ST.foreach values \expr -> do
    current <- STRef.read counter
    let result = translate (valueContext ctx) current expr
    -- Append only the new statements, without recopying the accumulated prefix
    -- or spreading a potentially large statement array into call arguments.
    ST.foreach result.stmts \stmt -> void $ STArray.push stmt stmts
    void $ STArray.push result.expr exprs
    void $ STRef.write result.nextId counter
  -- Both arrays are fresh and remain private until construction has finished.
  finalStmts <- STArray.unsafeFreeze stmts
  finalExprs <- STArray.unsafeFreeze exprs
  finalId <- STRef.read counter
  pure { stmts: finalStmts, exprs: finalExprs, nextId: finalId }

renameLocal :: TranslationContext -> String -> String
renameLocal ctx name = fromMaybe name (Map.lookup name ctx.boundVars)

-- | Recursive closures capture the renamed binding by reference so they see
-- | its eventual initialization. Ordinary captures keep PHP's value semantics.
captureVariable :: TranslationContext -> String -> String
captureVariable ctx name = if Array.elem name ctx.recursiveVars then "&" <> name else name

closureCaptures :: TranslationContext -> TcoExpr -> Array String
closureCaptures ctx expr = map (captureVariable ctx <<< renameLocal ctx)
  (Array.fromFoldable (freeVars expr))

-- | Bind a deforested `Data.Maybe` local (and its `.value0` projection),
-- | shadowing any outer deforested representation for that key.
bindUnboxedMaybe :: String -> UnboxedMaybe -> String -> TranslationContext -> TranslationContext
bindUnboxedMaybe oldKey unboxed valVar ctx =
  let
    shadowed = shadowLocalVar oldKey ctx
  in
    shadowed
      { unboxedMaybeVars = Map.insert oldKey unboxed shadowed.unboxedMaybeVars
      , scalarRecordVars =
          Map.insert oldKey (Map.insert "value0" valVar Map.empty) shadowed.scalarRecordVars
      }

endsWithGoto :: Array PhpExpr -> Boolean
endsWithGoto stmts = case Array.last stmts of
  Just (PhpGoto _) -> true
  _ -> false

effectBodyExpr :: TcoExpr -> TranslationResult -> PhpExpr
effectBodyExpr body resBody =
  if endsWithGoto resBody.stmts then resBody.expr
  else executeIfOpaque body resBody.expr

effectArmExpr :: TranslationContext -> TcoExpr -> TranslationResult -> PhpExpr
effectArmExpr ctx body resBody =
  if not ctx.inEffectBlock || isBranchOrFail body then resBody.expr
  else effectBodyExpr body resBody

peelLocalName :: TcoExpr -> Maybe String
peelLocalName expr = case peelType expr of
  TcoExpr _ (Local ident level) -> Just (localId ident level)
  _ -> Nothing

-- | True iff `target` is only scrutinized via `OpIsTag Data.Maybe.{Just,Nothing}`
-- | and `.value0`, without escaping or being captured by any closure,
-- | `EffectDefer`, or value-position implicit effect closure.
onlyUsesMaybeTagAndVal :: Boolean -> Maybe Ident -> Level -> TcoExpr -> Boolean
onlyUsesMaybeTagAndVal inEff0 targetIdent target = go inEff0
  where
  go inEff expr@(TcoExpr _ syntax)
    | not inEff && isEffectNode expr = unusedIn expr
    | otherwise = case syntax of
        Typed _ inner -> go inEff inner
        TypeApp inner _ -> go inEff inner
        PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Maybe")) (Ident tag))) subj)
          | (tag == "Just" || tag == "Nothing")
          , TcoExpr _ (Local _ l) <- peelType subj
          , l == target -> true
        Accessor subj (GetCtorField _ _ _ _ "value0" 0)
          | TcoExpr _ (Local _ l) <- peelType subj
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

  unusedIn e = totalUsagesOf (TcoLocal targetIdent target) (tcoAnalysisOf e) == 0

-- Terminal alternatives may share these slots: evaluating the binding itself
-- cannot introduce statements or capture a reference to the slot being written.
isSimpleBindingValue :: TcoExpr -> Boolean
isSimpleBindingValue expr = case peelType expr of
  TcoExpr _ (Local _ _) -> true
  TcoExpr _ (Accessor value _) -> isSimpleBindingValue value
  TcoExpr _ (Lit (LitInt _)) -> true
  TcoExpr _ (Lit (LitNumber _)) -> true
  TcoExpr _ (Lit (LitString _)) -> true
  TcoExpr _ (Lit (LitChar _)) -> true
  TcoExpr _ (Lit (LitBoolean _)) -> true
  _ -> false

wrapInStmts :: Array String -> Array PhpExpr -> PhpExpr -> PhpExpr
wrapInStmts _ [] expr = expr
wrapInStmts captures stmts expr = PhpCall (PhpFunction captures [] "" (stmts <> [ PhpReturn expr ]))
  []

totalUsagesOf :: TcoRef -> TcoAnalysis -> Int
totalUsagesOf ref (TcoAnalysis { usages }) = case Map.lookup ref usages of
  Just (TcoUsage { total }) -> total
  _ -> 0
