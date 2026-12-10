-- | Loop-invariant read-only record property hoisting for `while` and TCO loops.
-- | Hoists repeated `($obj)->{'prop'}` reads on loop-invariant, non-mutated
-- | records (such as typeclass dicts or Reader/config records) out of hot loops
-- | into local scalar registers, guarded against 0-trip dereference.
module Phpurs.PhpPass.PropPromote.LicmProps
  ( hoistReadOnlyProps
  , isPureCond
  , module PeelLicmReexport
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis
  ( SingleEntryLoop
  , collectLabels
  , hasGotoTo
  , isExitOnlyBlock
  , mentionsVar
  , sliceSingleEntryTcoLoop
  )
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks, mapChildren)
import Phpurs.PhpPass.PropPromote.PeelLicm (peelLicmInits) as PeelLicmReexport

hoistReadOnlyProps
  :: Set String -> Array PhpExpr -> { stmts :: Array PhpExpr, existing :: Set String }
hoistReadOnlyProps existing0 stmts0 = go existing0 [] 0 stmts0
  where
  go existing before i stmts
    | i >= A.length stmts = { stmts: before, existing }
    | Just loop <- sliceSingleEntryTcoLoop i stmts
    , Just res <- tryHoistTco existing loop =
        go res.existing (before <> res.emitted) 0 loop.suffix
    | otherwise = case A.index stmts i of
        Just (PhpWhile cond body) ->
          let
            after = A.drop (i + 1) stmts
          in
            case tryHoistWhile existing before cond body after of
              Just res -> go res.existing (before <> res.emitted) (i + 1) stmts
              Nothing ->
                let
                  bodyRes = hoistReadOnlyProps existing body
                in
                  go bodyRes.existing (A.snoc before (PhpWhile cond bodyRes.stmts)) (i + 1) stmts
        Just stmt ->
          let
            stmt' = mapBlocks (\b -> (hoistReadOnlyProps existing b).stmts) stmt
          in
            go existing (A.snoc before stmt') (i + 1) stmts
        Nothing -> { stmts: before, existing }

type HoistRes = { existing :: Set String, emitted :: Array PhpExpr }

tryHoistTco :: Set String -> SingleEntryLoop -> Maybe HoistRes
tryHoistTco existing loop = case A.uncons loop.body of
  Just { head: exitIf@(PhpIf exitCond exitBody []), tail: restBody }
    | isExitOnlyBlock loop.label loop.internalLabels exitBody -> do
        plan <- planHoist existing (Just exitCond) restBody
        let
          inits = map (\s -> PhpAssign s.reg (PhpRecordAccess (PhpVar s.obj) s.prop)) plan.slots
          rest' = map (rewriteReads plan.lookup) restBody
          emitted = [ exitIf ] <> inits <> [ PhpLabel loop.label, exitIf ] <> rest'
        Just { existing: plan.existing', emitted }
  _ -> Nothing

tryHoistWhile
  :: Set String
  -> Array PhpExpr
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe HoistRes
tryHoistWhile existing before cond body after =
  let
    internalLabels = collectLabels body
  in
    if
      not (isPureCond cond)
        ||
          ( not (Set.isEmpty internalLabels) &&
              (hasGotoTo internalLabels before || hasGotoTo internalLabels after)
          ) then
      Nothing
    else do
      plan <- planHoist existing Nothing body
      let
        inits = map (\s -> PhpAssign s.reg (PhpRecordAccess (PhpVar s.obj) s.prop)) plan.slots
        bodyRes = hoistReadOnlyProps plan.existing' (map (rewriteReads plan.lookup) body)
        emitted = [ PhpIf cond (inits <> [ PhpWhile cond bodyRes.stmts ]) [] ]
      Just { existing: bodyRes.existing, emitted }

type HoistSlot = { obj :: String, prop :: String, reg :: String }

type HoistPlan =
  { slots :: Array HoistSlot
  , lookup :: Map (Tuple String String) String
  , existing' :: Set String
  }

planHoist :: Set String -> Maybe PhpExpr -> Array PhpExpr -> Maybe HoistPlan
planHoist existing mbExitCond body =
  let
    scan = foldl scanStmt emptyScan body
    sureObjs = collectUncondDerefs body
    cands = A.filter
      ( \(Tuple obj prop) ->
          -- Exclude mutable `Ref`/`STRef` box field `->value`, which can change across calls.
          prop /= "value"
            && not (Set.member obj scan.assigned)
            && not (Set.member obj scan.mutated)
            && Set.member obj sureObjs
            && case mbExitCond of
              Just c -> not (mentionsVar obj c)
              Nothing -> true
      )
      (A.fromFoldable scan.reads)
    mkSlot (Tuple obj prop) =
      let
        reg = "__lp_" <> safeName obj <> "_" <> safeName prop
      in
        if Set.member reg existing then Nothing
        else Just { obj, prop, reg }
    slots = A.mapMaybe mkSlot cands
  in
    if A.null slots then Nothing
    else
      Just
        { slots
        , lookup: Map.fromFoldable (map (\s -> Tuple (Tuple s.obj s.prop) s.reg) slots)
        , existing': Set.union existing (Set.fromFoldable (map _.reg slots))
        }

type ScanAcc =
  { assigned :: Set String
  , mutated :: Set String
  , reads :: Set (Tuple String String)
  }

emptyScan :: ScanAcc
emptyScan = { assigned: Set.empty, mutated: Set.empty, reads: Set.empty }

scanStmt :: ScanAcc -> PhpExpr -> ScanAcc
scanStmt = go
  where
  go acc = case _ of
    PhpAssign v (PhpVar rhs) | v == rhs -> acc
    PhpAssign v rhs -> go (acc { assigned = Set.insert v acc.assigned }) rhs
    PhpUnset v -> acc { assigned = Set.insert v acc.assigned }
    PhpAssignExpr (PhpVar v) rhs -> go (acc { assigned = Set.insert v acc.assigned }) rhs
    PhpAssignExpr (PhpPropertyAccess (PhpVar obj) _) rhs ->
      go (acc { mutated = Set.insert obj acc.mutated }) rhs
    PhpAssignExpr (PhpRecordAccess (PhpVar obj) _) rhs ->
      go (acc { mutated = Set.insert obj acc.mutated }) rhs
    PhpRecordAccess (PhpVar obj) prop ->
      acc { reads = Set.insert (Tuple obj prop) acc.reads }
    other -> foldl go acc (localChildren other)

-- | Collect variables guaranteed to be dereferenced as an object on the first
-- | loop iteration before any unconditional exit or one-sided branch.
collectUncondDerefs :: Array PhpExpr -> Set String
collectUncondDerefs = go Set.empty
  where
  go acc stmts = case A.uncons stmts of
    Nothing -> acc
    Just { head, tail } -> case head of
      PhpAssign _ rhs -> go (Set.union acc (exprSureDerefs rhs)) tail
      PhpAssignExpr lhs rhs ->
        go (Set.union acc (Set.union (exprSureDerefs lhs) (exprSureDerefs rhs))) tail
      PhpIf cond t e ->
        let
          acc1 = Set.union acc (exprSureDerefs cond)
        in
          if A.null e then acc1
          else Set.union acc1 (Set.intersection (collectUncondDerefs t) (collectUncondDerefs e))
      PhpReturn e -> Set.union acc (exprSureDerefs e)
      PhpThrow e -> Set.union acc (exprSureDerefs e)
      PhpGoto _ -> acc
      PhpLabel _ -> acc
      PhpWhile _ _ -> acc
      PhpSwitch _ _ _ -> acc
      other -> go (Set.union acc (exprSureDerefs other)) tail

exprSureDerefs :: PhpExpr -> Set String
exprSureDerefs = go
  where
  go = case _ of
    PhpRecordAccess (PhpVar obj) _ -> Set.singleton obj
    PhpPropertyAccess (PhpVar obj) _ -> Set.singleton obj
    PhpTernary c t e -> Set.union (go c) (Set.intersection (go t) (go e))
    PhpBinOp op l _ | op == "&&" || op == "||" || op == "??" -> go l
    other -> foldl (\s c -> Set.union s (go c)) Set.empty (localChildren other)

isPureCond :: PhpExpr -> Boolean
isPureCond = go
  where
  go = case _ of
    PhpVar _ -> true
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    PhpNull -> true
    PhpBinOp _ l r -> go l && go r
    PhpUnaryOp _ e -> go e
    PhpPropertyAccess e _ -> go e
    PhpRecordAccess e _ -> go e
    PhpArrayIndex a i -> go a && go i
    PhpNamedCall "\\count" [ e ] -> go e
    PhpInstanceOf e _ -> go e
    _ -> false

rewriteReads :: Map (Tuple String String) String -> PhpExpr -> PhpExpr
rewriteReads lookup = go
  where
  go = case _ of
    PhpRecordAccess (PhpVar obj) prop
      | Just reg <- Map.lookup (Tuple obj prop) lookup -> PhpVar reg
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren go other
