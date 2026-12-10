-- | Guarded loop-invariant ADT property hoisting for TCO traversal loops.
-- |
-- | When a TCO loop has the BST/list traversal shape:
-- |   tco_loop_L:;
-- |   if ($node instanceof \Cls) { <uncond reads of $k->value0...>; ...; goto tco_loop_L; }
-- |   <exits>
-- | hoists invariant `PhpPropertyAccess` chains (depth 1..2) rooted at a
-- | non-mutated, non-tested variable `$k != $node` into a 0-trip-safe guard
-- | `if ($node instanceof \Cls) { $__la_0 = ...; }` right before `tco_loop_L:`.
module Phpurs.PhpPass.PropPromote.LicmAdt
  ( hoistTcoAdtProps
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (SingleEntryLoop, freshLocalName, sliceSingleEntryTcoLoop)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks, mapChildren)

hoistTcoAdtProps
  :: Set String -> Array PhpExpr -> { stmts :: Array PhpExpr, existing :: Set String }
hoistTcoAdtProps existing0 stmts0 = go existing0 [] 0 stmts0
  where
  go existing before i stmts
    | i >= A.length stmts = { stmts: before, existing }
    | Just loop <- sliceSingleEntryTcoLoop i stmts
    , Just res <- tryHoistGuardedTco existing loop =
        go res.existing (before <> res.emitted) 0 loop.suffix
    | otherwise = case A.index stmts i of
        Just stmt ->
          let
            stmt' = mapBlocks (\b -> (hoistTcoAdtProps existing b).stmts) stmt
          in
            go existing (A.snoc before stmt') (i + 1) stmts
        Nothing -> { stmts: before, existing }

type GuardedRes =
  { existing :: Set String
  , emitted :: Array PhpExpr
  }

tryHoistGuardedTco :: Set String -> SingleEntryLoop -> Maybe GuardedRes
tryHoistGuardedTco existing loop = case loop.body of
  [ PhpIf cond@(PhpInstanceOf (PhpVar loopVar) _) armBody [] ] ->
    let
      scan = foldl scanExpr emptyScan armBody
      leadingPaths = collectLeadingAdtPaths armBody
      validPaths = A.nubByEq (\a b -> a.key == b.key) $ A.filter
        ( \p ->
            p.root /= loopVar
              && not (Set.member p.root scan.assigned)
              && not (Set.member p.root scan.tested)
        )
        leadingPaths
    in
      if A.null validPaths then Nothing
      else
        let
          allocated = allocRegs existing validPaths
          inits = map (\s -> PhpAssign s.reg s.expr) allocated.slots
          arm' = map (rewritePaths allocated.lookup) armBody
          emitted =
            [ PhpIf cond inits []
            , PhpLabel loop.label
            , PhpIf cond arm' []
            ]
        in
          Just { existing: allocated.existing', emitted }
  _ -> Nothing

type AdtPath = { key :: String, root :: String, expr :: PhpExpr }

-- | Collect depth 1..2 `PhpPropertyAccess` chains evaluated unconditionally
-- | in the straight-line prefix of `armBody` before any branch/return/throw/call.
collectLeadingAdtPaths :: Array PhpExpr -> Array AdtPath
collectLeadingAdtPaths = go []
  where
  go acc stmts = case A.uncons stmts of
    Nothing -> acc
    Just { head, tail } -> case head of
      PhpAssign _ rhs ->
        let
          found = extractPathsFromExpr rhs
        in
          if hasSideEffectOrBranch rhs then acc <> found
          else go (acc <> found) tail
      PhpIf cond _ _ -> acc <> extractPathsFromExpr cond
      _ -> acc

extractPathsFromExpr :: PhpExpr -> Array AdtPath
extractPathsFromExpr expr = case matchAdtPath expr of
  Just p -> [ p ]
  Nothing -> case expr of
    PhpTernary c _ _ -> extractPathsFromExpr c
    PhpBinOp op a _ | op == "&&" || op == "||" || op == "??" -> extractPathsFromExpr a
    other -> A.concatMap extractPathsFromExpr (localChildren other)

matchAdtPath :: PhpExpr -> Maybe AdtPath
matchAdtPath = case _ of
  e@(PhpPropertyAccess (PhpVar r) p1) ->
    Just { key: r <> "." <> p1, root: r, expr: e }
  e@(PhpPropertyAccess (PhpPropertyAccess (PhpVar r) p1) p2) ->
    Just { key: r <> "." <> p1 <> "." <> p2, root: r, expr: e }
  _ -> Nothing

hasSideEffectOrBranch :: PhpExpr -> Boolean
hasSideEffectOrBranch = case _ of
  PhpCall _ _ -> true
  PhpNamedCall _ _ -> true
  PhpDirectCall _ _ -> true
  PhpThrow _ -> true
  other -> any hasSideEffectOrBranch (localChildren other)

type Scan = { assigned :: Set String, tested :: Set String }

emptyScan :: Scan
emptyScan = { assigned: Set.empty, tested: Set.empty }

-- | Track variables reassigned, mutated at any property/record/array depth,
-- | captured by reference, or type-tested inside the loop arm.
scanExpr :: Scan -> PhpExpr -> Scan
scanExpr acc = case _ of
  PhpAssign v rhs -> scanExpr (acc { assigned = Set.insert v acc.assigned }) rhs
  PhpUnset v -> acc { assigned = Set.insert v acc.assigned }
  PhpAssignExpr lhs rhs ->
    let
      acc1 = case rootMutatedVar lhs of
        Just v -> acc { assigned = Set.insert v acc.assigned }
        Nothing -> acc
    in
      scanExpr (scanExpr acc1 lhs) rhs
  PhpTryCatch tryB errVar catchB ->
    let
      acc0 = acc { assigned = Set.insert errVar acc.assigned }
    in
      foldl scanExpr (foldl scanExpr acc0 tryB) catchB
  PhpFunction caps _ _ _ -> addByRefCaps acc caps
  PhpCompactFunction caps _ _ _ -> addByRefCaps acc caps
  PhpInstanceOf (PhpVar v) _ -> acc { tested = Set.insert v acc.tested }
  other -> foldl scanExpr acc (localChildren other)
  where
  addByRefCaps st caps =
    foldl
      ( \s cap -> case String.stripPrefix (Pattern "&") cap of
          Just v -> s { assigned = Set.insert v s.assigned }
          Nothing -> s
      )
      st
      caps

rootMutatedVar :: PhpExpr -> Maybe String
rootMutatedVar = case _ of
  PhpVar v -> Just v
  PhpPropertyAccess inner _ -> rootMutatedVar inner
  PhpRecordAccess inner _ -> rootMutatedVar inner
  PhpArrayIndex inner _ -> rootMutatedVar inner
  _ -> Nothing

type Slot = { reg :: String, expr :: PhpExpr }

allocRegs
  :: Set String
  -> Array AdtPath
  -> { slots :: Array Slot, lookup :: Map String String, existing' :: Set String }
allocRegs existing0 =
  foldl step { slots: [], lookup: Map.empty, existing': existing0 }
  where
  step acc p =
    let
      reg = freshLocalName acc.existing' "__la_"
    in
      { slots: A.snoc acc.slots { reg, expr: p.expr }
      , lookup: Map.insert p.key reg acc.lookup
      , existing': Set.insert reg acc.existing'
      }

rewritePaths :: Map String String -> PhpExpr -> PhpExpr
rewritePaths lookup = go
  where
  go e = case matchAdtPath e of
    Just p | Just reg <- Map.lookup p.key lookup -> PhpVar reg
    _ -> case e of
      PhpFunction _ _ _ _ -> e
      PhpCompactFunction _ _ _ _ -> e
      other -> mapChildren go other
