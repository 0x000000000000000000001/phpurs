-- | Loop-invariant read-only record property hoisting for `while` and TCO loops.
-- | Hoists repeated `($obj)->{'prop'}` reads on loop-invariant, non-mutated
-- | records (such as typeclass dicts or Reader/config records) out of hot loops
-- | into local scalar registers, guarded against 0-trip dereference.
module Phpurs.PhpPass.PropPromote.LicmProps
  ( hoistReadOnlyProps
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
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.StArrayHoist.Analyze
  ( collectLabels
  , containsGoto
  , hasGotoTo
  , isExitOnlyBlock
  , isTcoLoopLabel
  )
import Phpurs.PhpPass.StArrayHoist.Fold (stmtMentionsVar)

hoistReadOnlyProps :: Set String -> Array PhpExpr -> Array PhpExpr
hoistReadOnlyProps existing0 = go existing0 []
  where
  go existing before remaining = case A.uncons remaining of
    Nothing -> before
    Just { head, tail } -> case head of
      PhpLabel lbl | isTcoLoopLabel lbl ->
        case tryHoistTco existing before lbl tail of
          Just res -> go res.existing (before <> res.emitted) res.afterLoop
          Nothing -> go existing (A.snoc before head) tail
      PhpWhile cond body ->
        case tryHoistWhile existing before cond body tail of
          Just res -> go res.existing (before <> res.emitted) tail
          Nothing ->
            let
              body' = hoistReadOnlyProps existing body
            in
              go existing (A.snoc before (PhpWhile cond body')) tail
      other -> go existing (A.snoc before (mapSubBlocks (hoistReadOnlyProps existing) other)) tail

type HoistRes = { existing :: Set String, emitted :: Array PhpExpr, afterLoop :: Array PhpExpr }

tryHoistTco :: Set String -> Array PhpExpr -> String -> Array PhpExpr -> Maybe HoistRes
tryHoistTco existing before lbl tail = do
  lastBackIdx <- A.findLastIndex (containsGoto lbl) tail
  let
    loopBody = A.take (lastBackIdx + 1) tail
    afterLoop = A.drop (lastBackIdx + 1) tail
    internalLabels = collectLabels loopBody
    protected = Set.insert lbl internalLabels
  if hasGotoTo protected before || hasGotoTo protected afterLoop then Nothing
  else case A.uncons loopBody of
    Just { head: exitIf@(PhpIf exitCond exitBody []), tail: restBody }
      | isExitOnlyBlock lbl internalLabels exitBody -> do
          plan <- planHoist existing (Just exitCond) restBody
          let
            inits = map (\s -> PhpAssign s.reg (PhpRecordAccess (PhpVar s.obj) s.prop)) plan.slots
            rest' = map (rewriteReads plan.lookup) restBody
            emitted = [ exitIf ] <> inits <> [ PhpLabel lbl, exitIf ] <> rest'
          Just { existing: plan.existing', emitted, afterLoop }
    _ -> Nothing

tryHoistWhile
  :: Set String
  -> Array PhpExpr
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe { existing :: Set String, emitted :: Array PhpExpr }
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
        body' = hoistReadOnlyProps plan.existing' (map (rewriteReads plan.lookup) body)
        emitted = [ PhpIf cond (inits <> [ PhpWhile cond body' ]) [] ]
      Just { existing: plan.existing', emitted }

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
          prop /= "value"
            && not (Set.member obj scan.assigned)
            && not (Set.member obj scan.mutated)
            && Set.member obj sureObjs
            && case mbExitCond of
              Just c -> not (stmtMentionsVar obj c)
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
    PhpFunction _ _ _ _ -> acc
    PhpCompactFunction _ _ _ _ -> acc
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
    PhpFunction _ _ _ _ -> Set.empty
    PhpCompactFunction _ _ _ _ -> Set.empty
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

mapSubBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapSubBlocks f = case _ of
  PhpIf cond t e -> PhpIf cond (f t) (f e)
  PhpWhile cond body -> PhpWhile cond (f body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (f tryB) errVar (f catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = f c.stmts }) cases) (map f mbDef)
  other -> other
