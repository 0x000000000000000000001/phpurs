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
  , optimizeChanged
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.List (List(..))
import Data.List as List
import Data.Map as Map
import Data.Maybe (Maybe(..), maybe)
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (stmtTerminates)
import Phpurs.PhpAst.Traversal (mapBlocks, mapChildren)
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

-- | Re-clean only declarations whose reference identity changed since `prevFile`
-- | (e.g. the subset of callers rewritten by post-clean `TailInline`).
optimizeChanged :: (PhpDecl -> PhpDecl -> Boolean) -> ClosedAdtMap -> PhpFile -> PhpFile -> PhpFile
optimizeChanged sameDecl closedAdts prevFile file =
  let
    allowSnocCow = file.namespace /= [ "Data", "Array" ]
    mergedAdts = Map.union closedAdts knownStdlibClosedAdts
    decls =
      if A.length prevFile.decls == A.length file.decls then
        A.zipWith
          (\prev cur -> if sameDecl cur prev then cur else cleanDecl mergedAdts allowSnocCow cur)
          prevFile.decls
          file.decls
      else map (cleanDecl mergedAdts allowSnocCow) file.decls
  in
    file { decls = decls }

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
  leaf@(PhpVar _) -> leaf
  leaf@(PhpGlobalVar _ _) -> leaf
  leaf@(PhpGlobalSlot _) -> leaf
  leaf@(PhpInt _) -> leaf
  leaf@(PhpNumber _) -> leaf
  leaf@(PhpString _) -> leaf
  leaf@(PhpBoolean _) -> leaf
  leaf@PhpNull -> leaf
  leaf@PhpContinue -> leaf
  leaf@(PhpRaw _) -> leaf
  leaf@(PhpUnset _) -> leaf
  leaf@(PhpGoto _) -> leaf
  leaf@(PhpLabel _) -> leaf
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
    nested = map (cleanNested closedAdts allowSnocCow) stmts0
    pass1 = step nested
    pass2 = if pass1 == nested then pass1 else step pass1
    noTemps = elimTcoTemps pass2
    matchLowered = lowerSingleArmMatchStmt noTemps
    snocDone = if allowSnocCow then lowerSnocCow refParams matchLowered else matchLowered
    switched = lowerAdtSwitches snocDone
    withCse = cseBlock Nothing switched
    noLabels = stripUnusedLabels withCse
  in
    compactTerminalCopies refParams (elimDeadTcoEntryCopies noLabels)

-- | Drop unreachable statements after `goto`/`return`/`throw` up to the next
-- | label, and drop redundant fallthrough `goto lbl;` immediately before `lbl:`.
stripDeadAfterJump :: Array PhpExpr -> Array PhpExpr
stripDeadAfterJump stmts = A.fromFoldable (List.reverse (go false Nil 0))
  where
  len = A.length stmts
  go dead acc i
    | i >= len = acc
    | otherwise = case A.index stmts i of
        Nothing -> acc
        Just head -> case head of
          PhpLabel _ -> go false (Cons head acc) (i + 1)
          _ | dead -> go true acc (i + 1)
          PhpGoto l -> case A.index stmts (i + 1) of
            Just (PhpLabel l') | l == l' -> go false acc (i + 1)
            _ -> go true (Cons head acc) (i + 1)
          PhpReturn _ -> go true (Cons head acc) (i + 1)
          PhpThrow _ -> go true (Cons head acc) (i + 1)
          other ->
            let
              cleaned = mapBlocks stripDeadAfterJump other
            in
              go (stmtTerminates cleaned) (Cons cleaned acc) (i + 1)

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
    PhpIf _ t e -> foldl go (foldl go acc t) e
    PhpWhile _ body -> foldl go acc body
    PhpTryCatch tryB _ catchB -> foldl go (foldl go acc tryB) catchB
    PhpSwitch _ cases mbDef ->
      let
        acc1 = foldl (\a c -> foldl go a c.stmts) acc cases
      in
        maybe acc1 (foldl go acc1) mbDef
    _ -> acc

filterLabels :: Set String -> Array PhpExpr -> Array PhpExpr
filterLabels used = A.mapMaybe keep
  where
  keep = case _ of
    PhpLabel l | not (Set.member l used) -> Nothing
    other -> Just (mapBlocks (filterLabels used) other)
