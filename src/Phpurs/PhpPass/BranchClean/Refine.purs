-- | Path-sensitive closed-ADT `instanceof` refinement for `BranchClean`.
-- |
-- | Tracks variables known to hold an instance of a specific final ADT class
-- | inside true branches of `if ($v instanceof \Cls)` (and `&&`-chained
-- | conjunctions). Redundant checks of the same class fold to `true`, while
-- | checks of disjoint sibling classes within the same closed ADT fold to
-- | `false` and eliminate dead fallback branches.
module Phpurs.PhpPass.BranchClean.Refine
  ( refineKnownTags
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (localChildren)
import Phpurs.PhpPass.BranchClean.TcoTemps (ClosedAdtMap)

type KnownClasses = Map String String

refineKnownTags :: ClosedAdtMap -> Array PhpExpr -> Array PhpExpr
refineKnownTags closedAdts = go Map.empty
  where
  go :: KnownClasses -> Array PhpExpr -> Array PhpExpr
  go known stmts = case A.uncons stmts of
    Nothing -> []
    Just { head, tail } -> case head of
      PhpLabel _ -> head A.: go Map.empty tail
      PhpWhile cond body ->
        let
          body' = go Map.empty body
        in
          PhpWhile cond body' A.: go Map.empty tail
      PhpIf cond t e -> case evalCond closedAdts known cond of
        KnownTrue -> go known (t <> tail)
        KnownFalse -> go known (e <> tail)
        Refined cond' added ->
          let
            tKnown = Map.union added known
            t' = go tKnown t
            e' = go known e
            assigned = Set.union (collectAssigned t') (collectAssigned e')
            nextKnown = deleteAll assigned known
          in
            PhpIf cond' t' e' A.: go nextKnown tail
      PhpSwitch subj cases mbDef ->
        let
          res = refineSwitch (go known) subj cases mbDef
        in
          res.stmt A.: go (deleteAll res.assigned known) tail
      PhpTryCatch tryB errVar catchB ->
        PhpTryCatch (go known tryB) errVar (go Map.empty catchB) A.: go Map.empty tail
      PhpAssign v rhs ->
        PhpAssign v rhs A.: go (updateAssignKnown v rhs known) tail
      PhpAssignExpr (PhpVar v) rhs ->
        PhpAssignExpr (PhpVar v) rhs A.: go (Map.delete v known) tail
      PhpUnset v ->
        PhpUnset v A.: go (Map.delete v known) tail
      other ->
        other A.: go (deleteAll (collectAssigned [ other ]) known) tail

updateAssignKnown :: String -> PhpExpr -> KnownClasses -> KnownClasses
updateAssignKnown v rhs known = case rhs of
  PhpVar src -> case Map.lookup src known of
    Just cls -> Map.insert v cls known
    Nothing -> Map.delete v known
  PhpNew cls _ -> Map.insert v cls known
  _ -> Map.delete v known

refineSwitch
  :: (Array PhpExpr -> Array PhpExpr)
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> { stmt :: PhpExpr, assigned :: Set String }
refineSwitch goBlock subj cases mbDef =
  let
    cases' = map (\c -> c { stmts = goBlock c.stmts }) cases
    mbDef' = map goBlock mbDef
    defAssigned = case mbDef' of
      Just d -> collectAssigned d
      Nothing -> Set.empty
    assigned = foldl (\s c -> Set.union s (collectAssigned c.stmts)) defAssigned cases'
  in
    { stmt: PhpSwitch subj cases' mbDef', assigned }

data CondEval
  = KnownTrue
  | KnownFalse
  | Refined PhpExpr KnownClasses

evalCond :: ClosedAdtMap -> KnownClasses -> PhpExpr -> CondEval
evalCond closedAdts known = case _ of
  PhpInstanceOf (PhpVar v) cls -> case Map.lookup v known of
    Just kCls
      | kCls == cls -> KnownTrue
      | isDisjointSibling closedAdts kCls cls -> KnownFalse
    _ -> Refined (PhpInstanceOf (PhpVar v) cls) (Map.singleton v cls)
  PhpBinOp "&&" l r -> case evalCond closedAdts known l of
    KnownFalse -> KnownFalse
    KnownTrue -> evalCond closedAdts known r
    Refined l' addL -> case evalCond closedAdts (Map.union addL known) r of
      KnownFalse -> KnownFalse
      KnownTrue -> Refined l' addL
      Refined r' addR -> Refined (PhpBinOp "&&" l' r') (Map.union addR addL)
  other -> Refined other Map.empty

isDisjointSibling :: ClosedAdtMap -> String -> String -> Boolean
isDisjointSibling closedAdts clsA clsB = case Map.lookup clsA closedAdts of
  Just family -> clsA /= clsB && Set.member clsB family
  Nothing -> false

deleteAll :: Set String -> KnownClasses -> KnownClasses
deleteAll vars known = foldl (\m v -> Map.delete v m) known vars

collectAssigned :: Array PhpExpr -> Set String
collectAssigned = foldl go Set.empty
  where
  go acc = case _ of
    PhpAssign v rhs -> go (Set.insert v acc) rhs
    PhpAssignExpr (PhpVar v) rhs -> go (Set.insert v acc) rhs
    PhpUnset v -> Set.insert v acc
    PhpFunction _ _ _ _ -> acc
    PhpCompactFunction _ _ _ _ -> acc
    other -> foldl go acc (localChildren other)
