-- | Hoist free variables accessed solely through a single constant record
-- | property out of a recursive worker before lifting or TCO lowering.
-- | Precondition: callers must only invoke `hoistSinglePropFvs` when `recBody`
-- | calls the worker unconditionally so hoisted property reads cannot fire
-- | speculatively.
module Phpurs.TastPass.LetRecLift.PropHoist (hoistSinglePropFvs) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (Binder, LetFrame, distinctBinderLevels, peel)
import Phpurs.TastPass.Common.Scope (foldNonShadowed, mapNonShadowed, maxBinderLevel, maxLevel)
import Phpurs.TastPass.LetRecLift.Support (collectFreeLocals)
import PureScript.Backend.Optimizer.CoreFn (Ident(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level(..))

hoistSinglePropFvs
  :: Level
  -> Array Binder
  -> NeutralExpr
  -> NeutralExpr
  -> Tuple (Array LetFrame) NeutralExpr
hoistSinglePropFvs goLvl qs goBody recBody =
  let
    paramLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) qs)
    rawFvs = collectFreeLocals (Set.insert goLvl paramLvls) goBody
  in
    -- Guard against the same `Level` appearing with distinct `Maybe Ident`
    -- spellings in `dedupBinders` (which deduplicates on the full `Binder`).
    if not (distinctBinderLevels rawFvs) then Tuple [] goBody
    else
      let
        base =
          max (unwrap goLvl)
            (max (maxBinderLevel qs) (max (maxLevel goBody) (maxLevel recBody))) + 1
        step acc (Tuple mbId fvLvl) =
          case soleRecordProp fvLvl goBody of
            Just prop ->
              let
                newLvl = Level acc.next
                newId = Just (Ident ("__prop_" <> prop))
                frame =
                  { ident: newId
                  , level: newLvl
                  , value: NeutralExpr (Accessor (NeutralExpr (Local mbId fvLvl)) (GetProp prop))
                  }
                body' = replacePropAccess fvLvl prop (NeutralExpr (Local newId newLvl)) acc.body
              in
                { next: acc.next + 1, frames: A.snoc acc.frames frame, body: body' }
            Nothing -> acc
        res = foldl step { next: base, frames: [], body: goBody } rawFvs
      in
        Tuple res.frames res.body

data PropUsage = Unused | SingleProp String | NonProp

combinePropUsage :: PropUsage -> PropUsage -> PropUsage
combinePropUsage Unused u = u
combinePropUsage u Unused = u
combinePropUsage (SingleProp a) (SingleProp b) | a == b = SingleProp a
combinePropUsage _ _ = NonProp

soleRecordProp :: Level -> NeutralExpr -> Maybe String
soleRecordProp target expr = case go expr of
  SingleProp p -> Just p
  _ -> Nothing
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor inner (GetProp prop)
      | Local _ l <- peel inner
      , l == target -> SingleProp prop
    Local _ l -> if l == target then NonProp else Unused
    other -> foldNonShadowed target (\acc child -> combinePropUsage acc (go child)) Unused other

replacePropAccess :: Level -> String -> NeutralExpr -> NeutralExpr -> NeutralExpr
replacePropAccess target prop replacement = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor inner (GetProp p)
      | p == prop
      , Local _ l <- peel inner
      , l == target -> replacement
    other -> mapNonShadowed target go other
