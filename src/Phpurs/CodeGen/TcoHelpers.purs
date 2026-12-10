-- | Shared TCO AST peelers, application flatteners, PHP symbol builders,
-- | dictionary predicates and common lowering fragments used across CodeGen.
module Phpurs.CodeGen.TcoHelpers
  ( exactGlobalFn
  , failMsgStmt
  , failedPatternMatchStmt
  , flattenAnyCall
  , flattenApp
  , inBoundsCheck
  , isEffectOrStApplicative
  , isEffectOrStMonad
  , isEffectOrStMonadRec
  , isFoldableArray
  , isMaybeJust
  , isMaybeNothing
  , justClass
  , leftClass
  , nothingClass
  , nothingInstance
  , peelType
  , qualifyCtorName
  , rightClass
  , tupleClass
  ) where

import Prelude

import Data.Array.NonEmpty (toArray)
import Data.Maybe (Maybe(..))
import Data.String (Pattern(..), Replacement(..), replaceAll)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), exactSuffix)
import Phpurs.PhpAst.Names (safeFuncName)
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

-- | Strip outer `Typed` and `TypeApp` wrappers from a TCO expression.
peelType :: TcoExpr -> TcoExpr
peelType expr@(TcoExpr _ syntax) = case syntax of
  Typed _ inner -> peelType inner
  TypeApp inner _ -> peelType inner
  _ -> expr

-- | Flatten nested curried (`App`) and uncurried (`UncurriedApp`) calls,
-- | peeling outer type annotations along the callee spine.
flattenAnyCall :: TcoExpr -> Tuple TcoExpr (Array TcoExpr)
flattenAnyCall expr = case peelType expr of
  TcoExpr _ (App fn args) ->
    let
      Tuple root prev = flattenAnyCall fn
    in
      Tuple root (prev <> toArray args)
  TcoExpr _ (UncurriedApp fn args) ->
    let
      Tuple root prev = flattenAnyCall fn
    in
      Tuple root (prev <> args)
  other -> Tuple other []

-- | Flatten nested curried (`App`) calls only, peeling outer type annotations.
flattenApp :: TcoExpr -> Tuple TcoExpr (Array TcoExpr)
flattenApp expr = case peelType expr of
  TcoExpr _ (App fn args) ->
    let
      Tuple root prev = flattenApp fn
    in
      Tuple root (prev <> toArray args)
  other -> Tuple other []

-- | Build the fully qualified PHP class name for a PureScript constructor from
-- | the raw dotted module name (preserving underscores inside module segments).
qualifyCtorName :: String -> String -> String
qualifyCtorName rawMod ctorName =
  let
    ns = replaceAll (Pattern ".") (Replacement "\\") rawMod
    modPrefix = replaceAll (Pattern ".") (Replacement "_") rawMod
    safeCtor = replaceAll (Pattern "'") (Replacement "_prime_") ctorName
  in
    "\\" <> ns <> "\\" <> modPrefix <> "_" <> safeCtor

-- | Build the fully qualified PHP exact-arity function name for a PureScript
-- | top-level binding from its raw dotted module name and identifier.
exactGlobalFn :: String -> String -> String
exactGlobalFn rawMod ident =
  let
    ns = replaceAll (Pattern ".") (Replacement "\\") rawMod
    modPrefix = replaceAll (Pattern ".") (Replacement "_") rawMod
  in
    "\\" <> ns <> "\\" <> safeFuncName (modPrefix <> "_" <> ident) <> exactSuffix

justClass :: String
justClass = qualifyCtorName "Data.Maybe" "Just"

nothingClass :: String
nothingClass = qualifyCtorName "Data.Maybe" "Nothing"

nothingInstance :: PhpExpr
nothingInstance = PhpRaw (nothingClass <> "::$instance")

leftClass :: String
leftClass = qualifyCtorName "Data.Either" "Left"

rightClass :: String
rightClass = qualifyCtorName "Data.Either" "Right"

tupleClass :: String
tupleClass = qualifyCtorName "Data.Tuple" "Tuple"

-- | Match the unsaturated `Data.Maybe.Just` constructor passed to `indexImpl` /
-- | `peekImpl` / `popImpl` / `shiftImpl` FFI helpers.
isMaybeJust :: TcoExpr -> Boolean
isMaybeJust expr = case peelType expr of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just"))) -> true
  _ -> false

-- | Match `Data.Maybe.Nothing` either as a bare `Var` or a nullary `CtorSaturated`.
isMaybeNothing :: TcoExpr -> Boolean
isMaybeNothing expr = case peelType expr of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing"))) -> true
  TcoExpr _ (CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ []) ->
    true
  _ -> false

-- | Emit `$idx >= 0 && $idx < \count($arr)` for safe array indexing.
inBoundsCheck :: PhpExpr -> PhpExpr -> PhpExpr
inBoundsCheck idxExpr arrExpr =
  PhpBinOp "&&"
    (PhpBinOp ">=" idxExpr (PhpInt 0))
    (PhpBinOp "<" idxExpr (PhpNamedCall "\\count" [ arrExpr ]))

-- | Throw a PHP `\RuntimeException` with the standard `at __FILE__:__LINE__`
-- | suffix matched by `TailInline`, `CopyCleanup` and `BranchClean.TcoTemps`,
-- | escaping `\`, `"` and `$` inside `msg`.
failMsgStmt :: String -> PhpExpr
failMsgStmt msg =
  let
    escaped =
      replaceAll (Pattern "$") (Replacement "\\$")
        ( replaceAll (Pattern "\"") (Replacement "\\\"")
            (replaceAll (Pattern "\\") (Replacement "\\\\") msg)
        )
  in
    PhpThrow (PhpRaw ("\"" <> escaped <> " at \" . __FILE__ . \":\" . __LINE__"))

failedPatternMatchStmt :: PhpExpr
failedPatternMatchStmt = failMsgStmt "Failed pattern match"

isEffectOrStMonadRec :: TcoExpr -> Boolean
isEffectOrStMonadRec expr = case peelType expr of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "monadRecEffect"))) ->
    true
  TcoExpr _ (Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadRecST"))) ->
    true
  _ -> false

isFoldableArray :: TcoExpr -> Boolean
isFoldableArray expr = case peelType expr of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Data.Foldable")) (Ident "foldableArray"))) -> true
  _ -> false

isEffectOrStMonad :: TcoExpr -> Boolean
isEffectOrStMonad expr = case peelType expr of
  TcoExpr _ (Var (Qualified (Just (ModuleName "Effect")) (Ident "monadEffect"))) -> true
  TcoExpr _ (Var (Qualified (Just (ModuleName "Control.Monad.ST.Internal")) (Ident "monadST"))) ->
    true
  _ -> false

-- | Match the `(apply, map, pure)` dictionary methods passed to `traverseArrayImpl`
-- | for `Effect` or `Control.Monad.ST.Internal`.
isEffectOrStApplicative :: TcoExpr -> TcoExpr -> TcoExpr -> Boolean
isEffectOrStApplicative applyE mapE pureE =
  ( isDictProp "Effect" "applyEffect" "apply" applyE
      && isDictProp "Effect" "functorEffect" "map" mapE
      && isDictProp "Effect" "applicativeEffect" "pure" pureE
  )
    ||
      ( isDictProp "Control.Monad.ST.Internal" "applyST" "apply" applyE
          && isDictProp "Control.Monad.ST.Internal" "functorST" "map" mapE
          && isDictProp "Control.Monad.ST.Internal" "applicativeST" "pure" pureE
      )
  where
  isDictProp modName dictName field e = case peelType e of
    TcoExpr _ (Accessor d (GetProp f)) | f == field -> case peelType d of
      TcoExpr _ (Var (Qualified (Just (ModuleName m)) (Ident n))) -> m == modName && n == dictName
      _ -> false
    _ -> false
