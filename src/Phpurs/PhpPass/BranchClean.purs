-- | General PHP-AST control-flow and branch cleanup:
-- |   1. Dead statements after unconditional `goto`/`return`/`throw`
-- |   2. Tail-branch slot elimination and simple 2-arm branch folding (`TailBranches`)
-- |   3. Hot-arm reordering and multi-arm switch/trichotomy lowering (`AdtDispatch`)
-- |   4. Path-sensitive closed-ADT `instanceof` refinement (`Refine`)
-- |   5. Acyclic TCO parameter-staging temp elimination (`TcoTemps`)
-- |   6. Copy-on-write `Data.Array.snoc` push lowering (`SnocCow`)
-- |   7. Local repeated immutable property-access CSE (`Cse`)
-- |   8. Unused label removal and entry/terminal copy compaction (`CopyCompact`)
module Phpurs.PhpPass.BranchClean
  ( optimize
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (allMentionedVars, stmtTerminates)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks, mapChildren)
import Phpurs.PhpPass.BranchClean.AdtDispatch
  ( foldTrichotomy
  , lowerAdtSwitches
  , reorderHotTagChains
  )
import Phpurs.PhpPass.BranchClean.CopyCompact
  ( compactTerminalCopies
  , elimDeadTcoEntryCopies
  , lowerSingleArmMatchStmt
  )
import Phpurs.PhpPass.BranchClean.Cse (cseBlock)
import Phpurs.PhpPass.BranchClean.Refine (refineKnownTags)
import Phpurs.PhpPass.BranchClean.SnocCow (lowerSnocCow)
import Phpurs.PhpPass.BranchClean.TailBranches (foldSimpleBranches, lowerTailBranches)
import Phpurs.PhpPass.BranchClean.TcoTemps (ClosedAdtMap, elimTcoTemps, knownStdlibClosedAdts)

optimize :: ClosedAdtMap -> PhpFile -> PhpFile
optimize closedAdts file =
  let
    -- Skip `Data.Array` itself so `Data.Array.snoc` is never rewritten in terms
    -- of an in-place push on its own implementation.
    allowSnocCow = file.namespace /= [ "Data", "Array" ]
    mergedAdts = Map.union closedAdts knownStdlibClosedAdts
  in
    file { decls = map (cleanDecl mergedAdts allowSnocCow) file.decls }

cleanDecl :: ClosedAdtMap -> Boolean -> PhpDecl -> PhpDecl
cleanDecl closedAdts allowSnocCow decl =
  decl { expression = cleanTopExpr closedAdts allowSnocCow decl.expression }

refParamSet :: Array { name :: String, type_ :: String } -> Set String
refParamSet args =
  Set.fromFoldable (A.mapMaybe (\a -> if a.type_ == "&" then Just a.name else Nothing) args)

cleanTopExpr :: ClosedAdtMap -> Boolean -> PhpExpr -> PhpExpr
cleanTopExpr closedAdts allowSnocCow = case _ of
  PhpNativeFunction name args ret body ->
    PhpNativeFunction name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpPrivateFunction name args ret body ->
    PhpPrivateFunction name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpUncurriedFunction name args ret body ->
    PhpUncurriedFunction name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpCompactLoop name args ret body ->
    PhpCompactLoop name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpGlobalAssign name rhs -> PhpGlobalAssign name (cleanNested closedAdts allowSnocCow rhs)
  other -> cleanNested closedAdts allowSnocCow other

cleanNested :: ClosedAdtMap -> Boolean -> PhpExpr -> PhpExpr
cleanNested closedAdts allowSnocCow = case _ of
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  other -> mapChildren (cleanNested closedAdts allowSnocCow) other

cleanBody :: ClosedAdtMap -> Boolean -> Set String -> Array PhpExpr -> Array PhpExpr
cleanBody closedAdts allowSnocCow refParams stmts0 =
  let
    step s =
      stripUnusedLabels
        ( foldTrichotomy
            ( foldSimpleBranches
                ( stripDeadAfterJump
                    ( refineKnownTags closedAdts
                        (reorderHotTagChains closedAdts (lowerTailBranches (stripDeadAfterJump s)))
                    )
                )
            )
        )
    pass1 = step (map (cleanNested closedAdts allowSnocCow) stmts0)
    pass2 = step pass1
    noTemps = elimTcoTemps pass2
    matchLowered = lowerSingleArmMatchStmt noTemps
    snocDone = if allowSnocCow then lowerSnocCow refParams matchLowered else matchLowered
    switched = lowerAdtSwitches snocDone
    withCse = cseBlock (allMentionedVars switched) switched
    noLabels = stripUnusedLabels withCse
  in
    compactTerminalCopies refParams (elimDeadTcoEntryCopies noLabels)

-- | Drop unreachable statements after `goto`/`return`/`throw` up to the next
-- | label, and drop redundant fallthrough `goto lbl;` immediately before `lbl:`.
stripDeadAfterJump :: Array PhpExpr -> Array PhpExpr
stripDeadAfterJump = go false []
  where
  go dead acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case head of
      PhpLabel _ -> go false (A.snoc acc head) tail
      _ | dead -> go true acc tail
      PhpGoto l -> case A.head tail of
        Just (PhpLabel l') | l == l' -> go false acc tail
        _ -> go true (A.snoc acc head) tail
      PhpReturn _ -> go true (A.snoc acc head) tail
      PhpThrow _ -> go true (A.snoc acc head) tail
      other ->
        let
          cleaned = mapBlocks stripDeadAfterJump other
        in
          go (stmtTerminates cleaned) (A.snoc acc cleaned) tail

-- | Drop any `PhpLabel` not targeted by any `PhpGoto` in the current function.
stripUnusedLabels :: Array PhpExpr -> Array PhpExpr
stripUnusedLabels stmts =
  let
    used = collectUsedGotos stmts
  in
    filterLabels used stmts

collectUsedGotos :: Array PhpExpr -> Set String
collectUsedGotos = foldl go Set.empty
  where
  go acc = case _ of
    PhpGoto l -> Set.insert l acc
    other -> foldl go acc (localChildren other)

filterLabels :: Set String -> Array PhpExpr -> Array PhpExpr
filterLabels used = A.mapMaybe keep
  where
  keep = case _ of
    PhpLabel l | not (Set.member l used) -> Nothing
    other -> Just (mapBlocks (filterLabels used) other)
