-- | Shared context, syntax inspection, and purity predicates for TAST
-- | simplification.
module Phpurs.TastPass.Simplify.Support
  ( module ReExports
  , SimplifyCtx
  , exprSize
  , extractQualIdent
  , flattenNeutralCall
  , freshenIfSameLevel
  , isNeutralEffectNode
  , isPureAllocOrAtom
  , isStrictAtomicPure
  , letMaxUsesCap
  , samePurePath
  , wrapLets
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldr)
import Data.Map (Map)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr (Binder, peel)
import Phpurs.TastPass.Common.Scope (hasFreeLevel, maxLevel, renameLevel)
import Phpurs.TastPass.Common.ScopeWalk (exprSizeCap) as ReExports
import Phpurs.TastPass.Common.ScopeWalk (exprSizeCap)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level(..))

type SimplifyCtx =
  { modName :: ModuleName
  , localArities :: Map Ident Int
  }

wrapLets :: Array (Tuple Binder NeutralExpr) -> NeutralExpr -> NeutralExpr
wrapLets bindings body =
  foldr (\(Tuple (Tuple mbId lvl) arg) acc -> NeutralExpr (Let mbId lvl arg acc)) body bindings

freshenIfSameLevel
  :: Level -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr -> Tuple Level NeutralExpr
freshenIfSameLevel outerLvl innerLvl outerVal outerBody innerBody =
  if innerLvl == outerLvl || hasFreeLevel innerLvl outerBody then
    let
      fresh = Level (max (maxLevel outerVal) (maxLevel outerBody) + 1)
    in
      Tuple fresh (renameLevel innerLvl fresh innerBody)
  else Tuple innerLvl innerBody

letMaxUsesCap :: Int
letMaxUsesCap = max 2 (max Budget.joinPointMaxUses Budget.smallInlineMaxUses) + 1

extractQualIdent :: Qualified Ident -> Ident
extractQualIdent (Qualified _ i) = i

flattenNeutralCall :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
flattenNeutralCall e = case peel e of
  App fn as ->
    let
      Tuple innerFn innerArgs = flattenNeutralCall fn
    in
      Tuple innerFn (innerArgs <> NEA.toArray as)
  UncurriedApp fn as ->
    let
      Tuple innerFn innerArgs = flattenNeutralCall fn
    in
      Tuple innerFn (innerArgs <> as)
  _ -> Tuple e []

samePurePath :: NeutralExpr -> NeutralExpr -> Boolean
samePurePath a b = case peel a, peel b of
  Local _ l1, Local _ l2 -> l1 == l2
  Accessor s1 (GetCtorField _ _ _ _ _ i1), Accessor s2 (GetCtorField _ _ _ _ _ i2) ->
    i1 == i2 && samePurePath s1 s2
  Accessor s1 (GetProp p1), Accessor s2 (GetProp p2) ->
    p1 == p2 && samePurePath s1 s2
  _, _ -> false

isNeutralEffectNode :: NeutralExpr -> Boolean
isNeutralEffectNode e = case peel e of
  EffectBind _ _ _ _ -> true
  EffectPure _ -> true
  PrimEffect _ -> true
  UncurriedEffectApp _ _ -> true
  Let _ _ _ body -> isNeutralEffectNode body
  LetRec _ _ body -> isNeutralEffectNode body
  _ -> false

-- | Strictly zero-allocation, zero-effect, zero-exception atomic expressions
-- | that may safely be duplicated across call sites.
isStrictAtomicPure :: NeutralExpr -> Boolean
isStrictAtomicPure e = case peel e of
  Local _ _ -> true
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> true
  Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident n))
    | n == "LT" || n == "EQ" || n == "GT" -> true
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
  Var (Qualified (Just (ModuleName "Data.List.Types")) (Ident "Nil")) -> true
  Var (Qualified (Just (ModuleName "Data.Map.Internal")) (Ident "Leaf")) -> true
  PrimUndefined -> true
  _ -> false

-- | Side-effect-free values (atoms, literals, lambdas, and pure constructor /
-- | array / record allocations) that may be safely dropped when unused.
-- | Unlike `LetRecLift.Support.isCheapAtomicVal`, this excludes arbitrary `Var`
-- | and `Accessor` reads and admits pure allocating constructors and closures.
isPureAllocOrAtom :: NeutralExpr -> Boolean
isPureAllocOrAtom e = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitArray xs) -> A.all isPureAllocOrAtom xs
  Lit (LitRecord props) -> A.all (\(Prop _ v) -> isPureAllocOrAtom v) props
  Local _ _ -> true
  Var (Qualified (Just (ModuleName "Data.Unit")) (Ident "unit")) -> true
  Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident n))
    | n == "LT" || n == "EQ" || n == "GT" -> true
  Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
  Var (Qualified (Just (ModuleName "Data.List.Types")) (Ident "Nil")) -> true
  Var (Qualified (Just (ModuleName "Data.Map.Internal")) (Ident "Leaf")) -> true
  PrimUndefined -> true
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  UncurriedEffectAbs _ _ -> true
  CtorDef _ _ _ _ -> true
  CtorSaturated _ _ _ _ args -> A.all (\(Tuple _ v) -> isPureAllocOrAtom v) args
  _ -> false

exprSize :: NeutralExpr -> Int
exprSize = exprSizeCap top
