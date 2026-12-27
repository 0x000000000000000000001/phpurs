-- | Dead write-only branch-slot elimination and structured `if`/`else` lowering
-- | for `Phpurs.PhpPass.BranchClean`:
-- |   1. Drops assignments to branch slots `$__tN` that are never read (removing
-- |      dead `Data.Unit.unit` / `null` stores while preserving side-effecting
-- |      RHS calls as bare statements).
-- |   2. Structures `if (c) { ...; goto end_branch_N; } elseBody... end_branch_N:;`
-- |      chains into clean PHP `if` / `else` blocks with zero `goto`s.
module Phpurs.PhpPass.BranchClean.DeadSlots
  ( elimDeadBranchSlots
  , structureEndBranchGotos
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis
  ( collectLabels
  , containsGoto
  , hasGotoTo
  , stripRef
  )
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (foldlLocalChildren, mapBlocks)
import Phpurs.PhpPass.BranchClean.TailBranches (isBranchSlotVar)

-- | Iteratively drop write-only `$__tN` branch-slot assignments (up to 4
-- | rounds so cascading `$__tOuter = $__tInner` chains collapse cleanly).
elimDeadBranchSlots :: Array PhpExpr -> Array PhpExpr
elimDeadBranchSlots = go 4
  where
  go n stmts
    | n <= 0 = stmts
    | otherwise =
        let
          assigned = collectAssignedSlots stmts
        in
          if Set.isEmpty assigned then stmts
          else
            let
              reads = collectReadVars stmts
              raws = collectRawStrings stmts
              isLive v = Set.member v reads || any (String.contains (Pattern ("$" <> safeName v)))
                raws
              dead = Set.filter (not <<< isLive) assigned
            in
              if Set.isEmpty dead then stmts
              else
                let
                  next = dropDeadSlotAssigns dead stmts
                in
                  if next == stmts then stmts else go (n - 1) next

collectAssignedSlots :: Array PhpExpr -> Set String
collectAssignedSlots = foldl go Set.empty
  where
  go acc = case _ of
    PhpAssign v rhs ->
      let
        acc1 = if isBranchSlotVar v then Set.insert v acc else acc
      in
        go acc1 rhs
    other -> foldlLocalChildren go acc other

collectReadVars :: Array PhpExpr -> Set String
collectReadVars = foldl go Set.empty
  where
  go acc = case _ of
    PhpVar v -> Set.insert v acc
    PhpAssign _ rhs -> go acc rhs
    PhpFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    PhpCompactFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    other -> foldlLocalChildren go acc other

collectRawStrings :: Array PhpExpr -> Array String
collectRawStrings = foldl go []
  where
  go acc = case _ of
    PhpRaw s -> A.snoc acc s
    other -> foldlLocalChildren go acc other

dropDeadSlotAssigns :: Set String -> Array PhpExpr -> Array PhpExpr
dropDeadSlotAssigns dead = A.concatMap go
  where
  go stmt = case stmt of
    PhpAssign v rhs | Set.member v dead -> case deadRhsToStmts rhs of
      Just stmts -> stmts
      Nothing -> [ stmt ]
    other -> [ mapBlocks (dropDeadSlotAssigns dead) other ]

deadRhsToStmts :: PhpExpr -> Maybe (Array PhpExpr)
deadRhsToStmts rhs
  | isPureDropRhs rhs = Just []
  | isBareEffectStmt rhs = Just [ rhs ]
  | PhpTernary cond t e <- rhs = do
      ts <- deadRhsToStmts t
      es <- deadRhsToStmts e
      if A.null ts && A.null es then Nothing
      else Just [ PhpIf cond ts es ]
  | otherwise = Nothing

isPureDropRhs :: PhpExpr -> Boolean
isPureDropRhs = case _ of
  PhpNull -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpVar _ -> true
  PhpGlobalSlot _ -> true
  PhpGlobalVar (Just [ "Data", "Unit" ]) "unit" -> true
  PhpRaw s -> String.contains (Pattern "::$instance") s
  _ -> false

isBareEffectStmt :: PhpExpr -> Boolean
isBareEffectStmt = case _ of
  PhpNamedCall _ _ -> true
  PhpCall _ _ -> true
  PhpDirectCall _ _ -> true
  PhpAssignExpr _ _ -> true
  _ -> false

-- | Convert sequential `if (c) { body; goto end_branch_N; } rest... end_branch_N:;`
-- | chains into structured `if (c) { body } else { rest... }` (or `if (c) { body }`
-- | when `rest` is empty), removing both the `goto` and the label.
structureEndBranchGotos :: Array PhpExpr -> Array PhpExpr
structureEndBranchGotos stmts0 = go [] 0 (map (mapBlocks structureEndBranchGotos) stmts0)
  where
  go acc i stmts
    | i >= A.length stmts = acc
    | otherwise = case A.index stmts i of
        Nothing -> acc
        Just stmt -> case matchBranchGotoIf stmt of
          Just { cond, thenInit, endLbl }
            | Just relJ <- A.findIndex (isLabel endLbl) (A.drop (i + 1) stmts) ->
                let
                  j = i + 1 + relJ
                  before = acc
                  after = A.drop (j + 1) stmts
                  middle = A.slice (i + 1) j stmts
                  innerLbls = collectLabels middle
                  safeOuter =
                    not (any (containsGoto endLbl) before)
                      && not (any (containsGoto endLbl) after)
                      && not (any (containsGoto endLbl) thenInit)
                      && not (hasGotoTo innerLbls before)
                      && not (hasGotoTo innerLbls after)
                      && not (hasGotoTo innerLbls thenInit)
                in
                  if not safeOuter then go (A.snoc acc stmt) (i + 1) stmts
                  else case rewriteChainToEnd endLbl middle of
                    Nothing -> go (A.snoc acc stmt) (i + 1) stmts
                    Just elseBody ->
                      let
                        structured = PhpIf cond thenInit elseBody
                      in
                        go (A.snoc acc structured) (j + 1) stmts
          _ -> go (A.snoc acc stmt) (i + 1) stmts

matchBranchGotoIf
  :: PhpExpr -> Maybe { cond :: PhpExpr, thenInit :: Array PhpExpr, endLbl :: String }
matchBranchGotoIf = case _ of
  PhpIf cond thenBody [] -> case A.unsnoc thenBody of
    Just { init, last: PhpGoto endLbl }
      | isJust (String.stripPrefix (Pattern "end_branch_") endLbl) ->
          Just { cond, thenInit: init, endLbl }
    _ -> Nothing
  _ -> Nothing

isLabel :: String -> PhpExpr -> Boolean
isLabel target = case _ of
  PhpLabel l -> l == target
  _ -> false

-- | Strip trailing `goto endLbl` from any tail-aligned `if` chain in `middle`,
-- | returning `Nothing` if `endLbl` appears in an unstructured position.
rewriteChainToEnd :: String -> Array PhpExpr -> Maybe (Array PhpExpr)
rewriteChainToEnd endLbl stmts =
  if not (any (containsGoto endLbl) stmts) then Just stmts
  else case A.uncons stmts of
    Nothing -> Just []
    Just { head, tail } -> case matchSameEndIf endLbl head of
      Just { cond, thenInit }
        | not (any (containsGoto endLbl) thenInit) -> do
            let innerLbls = collectLabels tail
            if hasGotoTo innerLbls thenInit then Nothing
            else do
              elseBody <- rewriteChainToEnd endLbl tail
              Just [ PhpIf cond thenInit elseBody ]
      _ ->
        if containsGoto endLbl head then Nothing
        else do
          rest <- rewriteChainToEnd endLbl tail
          Just (A.cons head rest)

matchSameEndIf :: String -> PhpExpr -> Maybe { cond :: PhpExpr, thenInit :: Array PhpExpr }
matchSameEndIf endLbl = case _ of
  PhpIf cond thenBody [] -> case A.unsnoc thenBody of
    Just { init, last: PhpGoto l } | l == endLbl -> Just { cond, thenInit: init }
    _ -> Nothing
  _ -> Nothing
