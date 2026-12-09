-- | Recognize explicit effect syntax and decide whether an expression must be
-- | executed through the runtime effect helper.
module Phpurs.CodeGen.Effects
  ( isAllEffectBranch
  , isBranchOrFail
  , isEffectLoopCall
  , isEffectNode
  , executeIfOpaque
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Pair(..))
import PureScript.Backend.Optimizer.Syntax as Syn

-- | Explicit effect syntax produces its result inside an effect block. Outside
-- | such a block, the same classification tells us to defer its execution.
isEffectNode :: TcoExpr -> Boolean
isEffectNode expr@(TcoExpr _ syntax) = case syntax of
  EffectBind _ _ _ _ -> true
  EffectPure _ -> true
  EffectDefer _ -> false
  PrimEffect _ -> true
  UncurriedEffectApp _ _ -> true
  App _ _ -> isEffectLoopCall expr
  UncurriedApp _ _ -> isEffectLoopCall expr
  Let _ _ _ body -> isEffectNode body
  LetRec _ _ body -> isEffectNode body
  -- Annotations preserve the body's evaluation convention, including when an
  -- EffectBind or EffectFn returns an already computed callable value.
  Typed _ body -> isEffectNode body
  Syn.TypeApp body _ -> isEffectNode body
  _ -> false

-- | Recognize saturated Effect/ST loop primitives lowered inline in effect blocks.
isEffectLoopCall :: TcoExpr -> Boolean
isEffectLoopCall expr =
  let
    Tuple head args = flattenEffectCall expr
  in
    case peelEffect head of
      Var (Qualified (Just (ModuleName modName)) (Ident name)) ->
        case modName, name, Array.length args of
          "Effect", "forE", 3 -> true
          "Control.Monad.ST.Internal", "for", 3 -> true
          "Effect", "foreachE", 2 -> true
          "Control.Monad.ST.Internal", "foreach", 2 -> true
          "Effect", "whileE", 2 -> true
          "Control.Monad.ST.Internal", "while", 2 -> true
          "Effect", "untilE", 1 -> true
          "Effect.Exception", "try", 1 -> true
          "Effect.Exception", "catchException", 2 -> true
          "Foreign.Object.ST", "poke", 3 -> true
          "Data.Foldable", "foldM", 5 ->
            case Array.index args 0, Array.index args 1 of
              Just foldDict, Just monadDict ->
                isFoldableArray foldDict && isEffectOrStMonad monadDict
              _, _ -> false
          "Control.Monad.Rec.Class", "tailRecM", 3 ->
            case Array.index args 0 of
              Just dict -> isEffectOrStMonadRec dict
              Nothing -> false
          _, _, _ -> false
      Accessor dict (GetProp "tailRecM") | Array.length args == 2 ->
        isEffectOrStMonadRec dict
      _ -> false

isEffectOrStMonadRec :: TcoExpr -> Boolean
isEffectOrStMonadRec d = case peelEffect d of
  Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "monadRecEffect")) -> true
  Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadRecST")) -> true
  _ -> false

isFoldableArray :: TcoExpr -> Boolean
isFoldableArray d = case peelEffect d of
  Var (Qualified (Just (ModuleName "Data.Foldable")) (Ident "foldableArray")) -> true
  _ -> false

isEffectOrStMonad :: TcoExpr -> Boolean
isEffectOrStMonad d = case peelEffect d of
  Var (Qualified (Just (ModuleName "Effect")) (Ident "monadEffect")) -> true
  Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadST")) -> true
  _ -> false

peelEffect :: TcoExpr -> BackendSyntax TcoExpr
peelEffect (TcoExpr _ s) = case s of
  Typed _ inner -> peelEffect inner
  Syn.TypeApp inner _ -> peelEffect inner
  other -> other

flattenEffectCall :: TcoExpr -> Tuple TcoExpr (Array TcoExpr)
flattenEffectCall e = case peelEffect e of
  App fn as ->
    let
      Tuple innerFn innerArgs = flattenEffectCall fn
    in
      Tuple innerFn (innerArgs <> NEA.toArray as)
  UncurriedApp fn as ->
    let
      Tuple innerFn innerArgs = flattenEffectCall fn
    in
      Tuple innerFn (innerArgs <> as)
  _ -> Tuple e []

isAllEffectBranch :: TcoExpr -> Boolean
isAllEffectBranch (TcoExpr _ syntax) = case syntax of
  Typed _ inner -> isAllEffectBranch inner
  Syn.TypeApp inner _ -> isAllEffectBranch inner
  Let _ _ _ body -> isAllEffectBranch body
  LetRec _ _ body -> isAllEffectBranch body
  Branch pairs def ->
    let
      branches = Array.snoc (map (\(Pair _ b) -> b) (NEA.toArray pairs)) def
      isFail (TcoExpr _ s) = case s of
        Fail _ -> true
        Typed _ inner -> isFail inner
        Syn.TypeApp inner _ -> isFail inner
        _ -> false
      isEff b = isEffectNode b || isAllEffectBranch b
    in
      Array.all (\b -> isFail b || isEff b) branches && Array.any isEff branches
  _ -> false

isBranchOrFail :: TcoExpr -> Boolean
isBranchOrFail (TcoExpr _ syntax) = case syntax of
  Branch _ _ -> true
  Fail _ -> true
  Let _ _ _ b -> isBranchOrFail b
  LetRec _ _ b -> isBranchOrFail b
  Typed _ b -> isBranchOrFail b
  Syn.TypeApp b _ -> isBranchOrFail b
  _ -> false

executeIfOpaque :: TcoExpr -> PhpExpr -> PhpExpr
executeIfOpaque expr phpExpr =
  if isEffectNode expr || isBranchOrFail expr then phpExpr
  else PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect) [ phpExpr ]
