-- | Direct PHP loop lowering for `Effect`/`ST` loop primitives (`forE`, `foreachE`,
-- | `whileE`, `untilE`, `ST.for`, `ST.foreach`, `ST.while`, `ST.run`,
-- | `unsafePerformEffect`) and `tailRecM` loops in `Effect`/`ST`.
module Phpurs.CodeGen.Loops.EffectLoops
  ( module SupportReexport
  , module TailRecReexport
  , translateEffectLoopCall
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque, isEffectNode)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common (flattenAnyCall, peelTco)
import Phpurs.CodeGen.Loops.EffectLoops.Exceptions (translateCatchEffect, translateTryEffect)
import Phpurs.CodeGen.Loops.EffectLoops.FoldM (translateFoldMEffect, translateTraverseEffect)
import Phpurs.CodeGen.Loops.EffectLoops.Iterators
  ( translateForLoop
  , translateForeachLoop
  , translateUntilLoop
  , translateWhileLoop
  )
import Phpurs.CodeGen.Loops.EffectLoops.Support (discardEffectStmt) as SupportReexport
import Phpurs.CodeGen.Loops.EffectLoops.Support (unwrapDefer)
import Phpurs.CodeGen.Loops.EffectLoops.TailRec (translateDirectTailRec)
import Phpurs.CodeGen.Loops.EffectLoops.TailRec (tryTranslateTailRecBind, tryTranslateTailRecLet) as TailRecReexport
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

-- | Lower saturated Effect/ST loop calls (when `ctx.inEffectBlock`) and
-- | `ST.Internal.run` / `Effect.Unsafe.unsafePerformEffect` (in any context).
translateEffectLoopCall
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
translateEffectLoopCall translate ctx nextId expr =
  let
    Tuple head args = flattenAnyCall expr
  in
    case peelTco head of
      Var (Qualified (Just (ModuleName modName)) (Ident name)) ->
        dispatchEffectNamedCall translate ctx nextId modName name args
      Accessor dict (GetProp "tailRecM")
        | ctx.inEffectBlock && isEffectOrStMonadRec dict -> case args of
            [ stepFn, initArg ] ->
              Just (translateDirectTailRec translate ctx nextId stepFn initArg)
            _ -> Nothing
      _ -> Nothing

dispatchEffectNamedCall
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchEffectNamedCall translate ctx nextId modName name args = case modName, name, args of
  "Control.Monad.ST.Internal", "run", [ eff ] ->
    Just (translateRunEffect translate ctx nextId eff)
  "Effect.Unsafe", "unsafePerformEffect", [ eff ] ->
    Just (translateRunEffect translate ctx nextId eff)
  "Effect", "forE", [ lo, hi, fn ] | ctx.inEffectBlock ->
    Just (translateForLoop translate ctx nextId lo hi fn)
  "Control.Monad.ST.Internal", "for", [ lo, hi, fn ] | ctx.inEffectBlock ->
    Just (translateForLoop translate ctx nextId lo hi fn)
  "Effect", "foreachE", [ xs, fn ] | ctx.inEffectBlock ->
    Just (translateForeachLoop translate ctx nextId xs fn)
  "Control.Monad.ST.Internal", "foreach", [ xs, fn ] | ctx.inEffectBlock ->
    Just (translateForeachLoop translate ctx nextId xs fn)
  "Effect", "whileE", [ cond, body ] | ctx.inEffectBlock ->
    Just (translateWhileLoop translate ctx nextId cond body)
  "Control.Monad.ST.Internal", "while", [ cond, body ] | ctx.inEffectBlock ->
    Just (translateWhileLoop translate ctx nextId cond body)
  "Effect", "untilE", [ body ] | ctx.inEffectBlock ->
    Just (translateUntilLoop translate ctx nextId body)
  "Effect.Exception", "try", [ action ] | ctx.inEffectBlock ->
    Just (translateTryEffect translate ctx nextId action)
  "Effect.Exception", "catchException", [ handler, action ] | ctx.inEffectBlock ->
    Just (translateCatchEffect translate ctx nextId handler action)
  "Control.Monad.Rec.Class", "tailRecM", [ dict, stepFn, initArg ]
    | ctx.inEffectBlock && isEffectOrStMonadRec dict ->
        Just (translateDirectTailRec translate ctx nextId stepFn initArg)
  "Foreign.Object.ST", "poke", [ k, v, obj ] | ctx.inEffectBlock ->
    Just (translateForeignObjectPoke translate ctx nextId k v obj)
  "Data.Foldable", "foldM", [ foldDict, monadDict, fn, initArg, xs ]
    | ctx.inEffectBlock && isFoldableArray foldDict && isEffectOrStMonad monadDict ->
        Just (translateFoldMEffect translate ctx nextId fn initArg xs)
  "Data.Traversable", "traverseArrayImpl", [ applyE, mapE, pureE, fn, xs ]
    | ctx.inEffectBlock && isEffectOrStApplicative applyE mapE pureE ->
        Just (translateTraverseEffect translate ctx nextId fn xs)
  _, _, _ -> Nothing

isEffectOrStApplicative :: TcoExpr -> TcoExpr -> TcoExpr -> Boolean
isEffectOrStApplicative applyE mapE pureE =
  ( isProp "Effect" "applyEffect" "apply" applyE
      && isProp "Effect" "functorEffect" "map" mapE
      && isProp "Effect" "applicativeEffect" "pure" pureE
  )
    ||
      ( isProp "Control.Monad.ST.Internal" "applyST" "apply" applyE
          && isProp "Control.Monad.ST.Internal" "functorST" "map" mapE
          && isProp "Control.Monad.ST.Internal" "applicativeST" "pure" pureE
      )
  where
  isProp modName dictName field e = case peelTco e of
    Accessor d (GetProp f) | f == field -> case peelTco d of
      Var (Qualified (Just (ModuleName m)) (Ident n)) -> m == modName && n == dictName
      _ -> false
    _ -> false

isEffectOrStMonadRec :: TcoExpr -> Boolean
isEffectOrStMonadRec d = case peelTco d of
  Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "monadRecEffect")) -> true
  Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadRecST")) -> true
  _ -> false

isFoldableArray :: TcoExpr -> Boolean
isFoldableArray d = case peelTco d of
  Var (Qualified (Just (ModuleName "Data.Foldable")) (Ident "foldableArray")) -> true
  _ -> false

isEffectOrStMonad :: TcoExpr -> Boolean
isEffectOrStMonad d = case peelTco d of
  Var (Qualified (Just (ModuleName "Effect")) (Ident "monadEffect")) -> true
  Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadST")) -> true
  _ -> false

translateRunEffect :: Translate -> TranslationContext -> Int -> TcoExpr -> TranslationResult
translateRunEffect translate ctx nextId eff =
  let
    Tuple wasDefer inner = unwrapDefer eff
  in
    if wasDefer || isEffectNode inner then
      let
        res = translate ((valueContext ctx) { inEffectBlock = true }) nextId inner
      in
        { stmts: res.stmts
        , expr: executeIfOpaque inner res.expr
        , nextId: res.nextId
        }
    else
      let
        res = translateValue translate ctx nextId eff
      in
        { stmts: res.stmts
        , expr: PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect) [ res.expr ]
        , nextId: res.nextId
        }

-- | Lower `Foreign.Object.ST.poke k v m` inside an Effect/ST block directly
-- | into property assignment with NUL/`\x01` key escaping (zero thunk closure).
translateForeignObjectPoke
  :: Translate -> TranslationContext -> Int -> TcoExpr -> TcoExpr -> TcoExpr -> TranslationResult
translateForeignObjectPoke translate ctx nextId kExpr vExpr objExpr =
  let
    resK = translateValue translate ctx nextId kExpr
    resV = translateValue translate ctx resK.nextId vExpr
    resObj = translateValue translate ctx resV.nextId objExpr
    baseId = resObj.nextId
    kVar = "__fo_k_" <> show baseId
    ekVar = "__fo_ek_" <> show baseId
    objVar = "__fo_obj_" <> show baseId
    escapeExpr = PhpRaw
      ( "($" <> kVar <> " !== '' && ($" <> kVar <> "[0] === \"\\0\" || $" <> kVar
          <> "[0] === \"\\x01\")) ? \"\\x01\" . $"
          <> kVar
          <> " : $"
          <> kVar
      )
  in
    { stmts:
        resK.stmts <> resV.stmts <> resObj.stmts <>
          [ PhpAssign kVar resK.expr
          , PhpAssign ekVar escapeExpr
          , PhpAssign objVar resObj.expr
          , PhpAssignExpr (PhpRaw ("($" <> objVar <> ")->{$" <> ekVar <> "}")) resV.expr
          ]
    , expr: PhpVar objVar
    , nextId: baseId + 1
    }
