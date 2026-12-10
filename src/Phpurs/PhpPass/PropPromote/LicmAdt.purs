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
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.StArrayHoist.Analyze
  ( collectLabels
  , containsGoto
  , hasGotoTo
  , isTcoLoopLabel
  )

hoistTcoAdtProps :: Set String -> Array PhpExpr -> Array PhpExpr
hoistTcoAdtProps existing0 = go existing0 []
  where
  go existing before remaining = case A.uncons remaining of
    Nothing -> before
    Just { head, tail } -> case head of
      PhpLabel lbl | isTcoLoopLabel lbl ->
        case tryHoistGuardedTco existing before lbl tail of
          Just res -> go res.existing (before <> res.emitted) res.afterLoop
          Nothing -> go existing (A.snoc before head) tail
      other -> go existing (A.snoc before (mapSubBlocks (hoistTcoAdtProps existing) other)) tail

type GuardedRes =
  { existing :: Set String
  , emitted :: Array PhpExpr
  , afterLoop :: Array PhpExpr
  }

tryHoistGuardedTco :: Set String -> Array PhpExpr -> String -> Array PhpExpr -> Maybe GuardedRes
tryHoistGuardedTco existing before lbl tail = do
  lastBackIdx <- A.findLastIndex (containsGoto lbl) tail
  let
    loopBody = A.take (lastBackIdx + 1) tail
    afterLoop = A.drop (lastBackIdx + 1) tail
    internalLabels = collectLabels loopBody
    protected = Set.insert lbl internalLabels
  if hasGotoTo protected before || hasGotoTo protected afterLoop then Nothing
  else case loopBody of
    [ PhpIf cond@(PhpInstanceOf (PhpVar loopVar) _) armBody [] ] -> do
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
      if A.null validPaths then Nothing
      else
        let
          allocated = allocRegs existing validPaths
          inits = map (\s -> PhpAssign s.reg s.expr) allocated.slots
          arm' = map (rewritePaths allocated.lookup) armBody
          emitted =
            [ PhpIf cond inits []
            , PhpLabel lbl
            , PhpIf cond arm' []
            ]
        in
          Just { existing: allocated.existing', emitted, afterLoop }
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
    PhpFunction _ _ _ _ -> []
    PhpCompactFunction _ _ _ _ -> []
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
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any hasSideEffectOrBranch (localChildren other)

type Scan = { assigned :: Set String, tested :: Set String }

emptyScan :: Scan
emptyScan = { assigned: Set.empty, tested: Set.empty }

scanExpr :: Scan -> PhpExpr -> Scan
scanExpr acc = case _ of
  PhpAssign v rhs -> scanExpr (acc { assigned = Set.insert v acc.assigned }) rhs
  PhpUnset v -> acc { assigned = Set.insert v acc.assigned }
  PhpAssignExpr (PhpVar v) rhs -> scanExpr (acc { assigned = Set.insert v acc.assigned }) rhs
  PhpAssignExpr (PhpPropertyAccess (PhpVar v) _) rhs ->
    scanExpr (acc { assigned = Set.insert v acc.assigned }) rhs
  PhpInstanceOf (PhpVar v) _ -> acc { tested = Set.insert v acc.tested }
  PhpFunction _ _ _ _ -> acc
  PhpCompactFunction _ _ _ _ -> acc
  other -> foldl scanExpr acc (localChildren other)

type Slot = { reg :: String, expr :: PhpExpr }

allocRegs
  :: Set String
  -> Array AdtPath
  -> { slots :: Array Slot, lookup :: Map String String, existing' :: Set String }
allocRegs existing0 paths =
  foldl step { slots: [], lookup: Map.empty, existing': existing0, idx: 0 } paths
    # \r -> { slots: r.slots, lookup: r.lookup, existing': r.existing' }
  where
  step acc p =
    let
      next = freshReg acc.existing' acc.idx
    in
      { slots: A.snoc acc.slots { reg: next.reg, expr: p.expr }
      , lookup: Map.insert p.key next.reg acc.lookup
      , existing': Set.insert next.reg acc.existing'
      , idx: next.nextIdx
      }

freshReg :: Set String -> Int -> { reg :: String, nextIdx :: Int }
freshReg used i =
  let
    cand = "__la_" <> show i
  in
    if Set.member cand used then freshReg used (i + 1)
    else { reg: cand, nextIdx: i + 1 }

rewritePaths :: Map String String -> PhpExpr -> PhpExpr
rewritePaths lookup = go
  where
  go e = case matchAdtPath e of
    Just p | Just reg <- Map.lookup p.key lookup -> PhpVar reg
    _ -> case e of
      PhpFunction _ _ _ _ -> e
      PhpCompactFunction _ _ _ _ -> e
      other -> mapChildren go other

mapSubBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapSubBlocks f = case _ of
  PhpIf cond t e -> PhpIf cond (f t) (f e)
  PhpWhile cond body -> PhpWhile cond (f body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (f tryB) errVar (f catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = f c.stmts }) cases) (map f mbDef)
  other -> other
