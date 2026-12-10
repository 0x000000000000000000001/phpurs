-- | Shared inspection and construction of the optimizer's typed expressions.
-- | These helpers do not establish a pass-specific purity or ownership proof.
module Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , LetFrame
  , bounded
  , collectFlatApps
  , distinct
  , distinctBinderLevels
  , extractLetFrames
  , hasType
  , int
  , integer
  , isLocalBinder
  , isQualVar
  , local
  , peel
  , peelOuterTyped
  , qualified
  , require
  , rewrapLetFrames
  , rewrapOuterTyped
  , scalarInput
  , signature
  , typed
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl, foldr)
import Data.List (List(..))
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import PureScript.Backend.Optimizer.CoreFn
  ( ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)
import PureScript.Backend.Optimizer.Syntax as Syn

type Binder = Tuple (Maybe Ident) Level

type LetFrame = { ident :: Maybe Ident, level :: Level, value :: NeutralExpr }

-- | `Maybe`-based proof guard used by passes that cannot fail softly.
require :: Boolean -> Maybe Unit
require true = Just unit
require false = Nothing

-- | Check `NeutralExpr` size, depth and immediate width before a pass walks
-- | recursively. The PHP-AST counterpart is local to its pass.
bounded :: Int -> NeutralExpr -> Boolean
bounded cap expr = go 0 (Cons (Tuple 0 expr) Nil)
  where
  go count _ | count > cap = false
  go _ Nil = true
  go count (Cons (Tuple depth (NeutralExpr syntax)) rest)
    | depth > Budget.boundedDepth || foldl (\n _ -> n + 1) 0 syntax > Budget.boundedWidth = false
    | otherwise = go (count + 1)
        (foldr (\child acc -> Cons (Tuple (depth + 1) child) acc) rest syntax)

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ e)) = peel e
peel (NeutralExpr (Syn.TypeApp e _)) = peel e
peel (NeutralExpr syntax) = syntax

peelOuterTyped :: NeutralExpr -> Tuple (Array ExprType) NeutralExpr
peelOuterTyped (NeutralExpr (Typed ty inner)) =
  let
    Tuple tys core = peelOuterTyped inner
  in
    Tuple (A.cons ty tys) core
peelOuterTyped e = Tuple [] e

rewrapOuterTyped :: Array ExprType -> NeutralExpr -> NeutralExpr
rewrapOuterTyped tys e = foldr (\ty acc -> NeutralExpr (Typed ty acc)) e tys

collectFlatApps :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectFlatApps e = case peel e of
  App fn args ->
    let
      Tuple h earlier = collectFlatApps fn
    in
      Tuple h (earlier <> NEA.toArray args)
  _ -> Tuple e []

extractLetFrames :: NeutralExpr -> Tuple (Array LetFrame) NeutralExpr
extractLetFrames e = case peel e of
  Let ident level value body ->
    let
      Tuple rest inner = extractLetFrames body
    in
      Tuple (A.cons { ident, level, value } rest) inner
  _ -> Tuple [] e

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

hasType :: ExprType -> NeutralExpr -> Boolean
hasType ty (NeutralExpr (Typed actual _)) = ty == actual
hasType ty (NeutralExpr (Syn.TypeApp e _)) = hasType ty e
hasType _ _ = false

local :: Level -> NeutralExpr -> Boolean
local level expr = case peel expr of
  Local _ actual -> level == actual
  _ -> false

integer :: NeutralExpr -> Maybe Int
integer expr = case peel expr of
  Lit (LitInt n) -> Just n
  _ -> Nothing

typed :: ExprType -> NeutralExpr -> NeutralExpr
typed ty = NeutralExpr <<< Typed ty

int :: Int -> NeutralExpr
int = typed Int <<< NeutralExpr <<< Lit <<< LitInt

-- | Match both components when the proof depends on the exact binder.
isLocalBinder :: Binder -> NeutralExpr -> Boolean
isLocalBinder binder expr = case peel expr of
  Local ident level -> binder == Tuple ident level
  _ -> false

-- | Build a module-qualified identifier.
qualified :: String -> String -> Qualified Ident
qualified mn ident = Qualified (Just (ModuleName mn)) (Ident ident)

-- | Check whether `expr` (after peeling types) is a `Var` referencing `mn.ident`.
isQualVar :: String -> String -> NeutralExpr -> Boolean
isQualVar mn ident expr = case peel expr of
  Var q -> q == qualified mn ident
  _ -> false

-- | Whether all elements of `xs` are pairwise distinct.
distinct :: forall a. Ord a => Array a -> Boolean
distinct xs = Set.size (Set.fromFoldable xs) == A.length xs

-- | Whether all binders carry pairwise distinct lexical levels.
distinctBinderLevels :: Array Binder -> Boolean
distinctBinderLevels bs = distinct (map (\(Tuple _ l) -> l) bs)

-- | Whether `expr` is an `Int`-typed integer literal or an already-evaluated
-- | lexical local present in `available`.
scalarInput :: Set Binder -> NeutralExpr -> Boolean
scalarInput available expr = hasType Int expr && case peel expr of
  Lit (LitInt _) -> true
  Local ident level -> Set.member (Tuple ident level) available
  _ -> false

-- | Find the first function annotation, retaining its argument and result types.
signature :: NeutralExpr -> Maybe { args :: Array ExprType, ret :: ExprType }
signature (NeutralExpr (Typed (Func args ret) _)) = Just { args, ret }
signature (NeutralExpr (Typed _ e)) = signature e
signature (NeutralExpr (Syn.TypeApp e _)) = signature e
signature _ = Nothing
