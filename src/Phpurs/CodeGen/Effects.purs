-- | Recognize explicit effect syntax and decide whether an expression must be
-- | executed through the runtime effect helper.
module Phpurs.CodeGen.Effects
  ( executeIfOpaque
  , isAllEffectBranch
  , isBranchOrFail
  , isEffectNode
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.TcoHelpers
  ( flattenAnyCall
  , isEffectOrStApplicative
  , isEffectOrStMonad
  , isEffectOrStMonadRec
  , isFoldableArray
  , peelType
  )
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Pair(..))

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
  TypeApp body _ -> isEffectNode body
  _ -> false

-- | Recognize saturated Effect/ST loop primitives lowered inline in effect blocks.
isEffectLoopCall :: TcoExpr -> Boolean
isEffectLoopCall expr =
  let
    Tuple head args = flattenAnyCall expr
  in
    case peelType head of
      TcoExpr _ (Var (Qualified (Just (ModuleName modName)) (Ident name))) ->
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
          "Data.Traversable", "traverseArrayImpl", 5 ->
            case Array.index args 0, Array.index args 1, Array.index args 2 of
              Just applyE, Just mapE, Just pureE ->
                isEffectOrStApplicative applyE mapE pureE
              _, _, _ -> false
          "Control.Monad.Rec.Class", "tailRecM", 3 ->
            case Array.index args 0 of
              Just dict -> isEffectOrStMonadRec dict
              Nothing -> false
          _, _, _ -> false
      TcoExpr _ (Accessor dict (GetProp "tailRecM")) | Array.length args == 2 ->
        isEffectOrStMonadRec dict
      _ -> false

isAllEffectBranch :: TcoExpr -> Boolean
isAllEffectBranch (TcoExpr _ syntax) = case syntax of
  Typed _ inner -> isAllEffectBranch inner
  TypeApp inner _ -> isAllEffectBranch inner
  Let _ _ _ body -> isAllEffectBranch body
  LetRec _ _ body -> isAllEffectBranch body
  Branch pairs def ->
    let
      branches = Array.snoc (map (\(Pair _ b) -> b) (NEA.toArray pairs)) def
      isFail (TcoExpr _ s) = case s of
        Fail _ -> true
        Typed _ inner -> isFail inner
        TypeApp inner _ -> isFail inner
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
  TypeApp b _ -> isBranchOrFail b
  _ -> false

executeIfOpaque :: TcoExpr -> PhpExpr -> PhpExpr
executeIfOpaque expr phpExpr =
  if isEffectNode expr || isBranchOrFail expr then phpExpr
  else PhpNamedCall (RuntimeNames.qualified RuntimeNames.executeEffect) [ phpExpr ]
