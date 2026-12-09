-- | Shared context, syntax inspection and purity predicates for TAST
-- | simplification.
module Phpurs.TastPass.Simplify.Support
  ( LetFrame
  , SimplifyCtx
  , collectFlatApps
  , exprSize
  , extractQualIdent
  , flattenNeutralCall
  , isCheapPure
  , isLocalLevel
  , isNeutralEffectNode
  , isStrictAtomicPure
  , peel
  , rewrapLetFrames
  , samePurePath
  , wrapLets
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl, foldr)
import Data.Map (Map)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level)
import PureScript.Backend.Optimizer.Syntax as Syn

type SimplifyCtx =
  { modName :: ModuleName
  , localArities :: Map Ident Int
  }

type LetFrame = { ident :: Maybe Ident, level :: Level, value :: NeutralExpr }

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ inner)) = peel inner
peel (NeutralExpr (Syn.TypeApp inner _)) = peel inner
peel (NeutralExpr s) = s

wrapLets :: Array (Tuple (Tuple (Maybe Ident) Level) NeutralExpr) -> NeutralExpr -> NeutralExpr
wrapLets bindings body =
  foldr (\(Tuple (Tuple mbId lvl) arg) acc -> NeutralExpr (Let mbId lvl arg acc)) body bindings

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

extractQualIdent :: Qualified Ident -> Ident
extractQualIdent (Qualified _ i) = i

collectFlatApps :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
collectFlatApps e = case peel e of
  App fn args ->
    let
      Tuple h earlier = collectFlatApps fn
    in
      Tuple h (earlier <> NEA.toArray args)
  _ -> Tuple e []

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

isLocalLevel :: Level -> NeutralExpr -> Boolean
isLocalLevel target e = case peel e of
  Local _ l -> l == target
  _ -> false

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

isCheapPure :: NeutralExpr -> Boolean
isCheapPure e = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitArray xs) -> A.all isCheapPure xs
  Lit (LitRecord props) -> A.all (\(Prop _ v) -> isCheapPure v) props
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
  CtorSaturated _ _ _ _ args -> A.all (\(Tuple _ v) -> isCheapPure v) args
  _ -> false

exprSize :: NeutralExpr -> Int
exprSize (NeutralExpr syntax) = 1 + foldl (\acc child -> acc + exprSize child) 0 syntax
