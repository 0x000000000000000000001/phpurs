-- | Loop-invariant read-only record property hoisting for `while` and TCO loops.
-- | Hoists repeated `($obj)->{'prop'}` reads on loop-invariant, non-mutated
-- | records (such as typeclass dicts or Reader/config records) out of hot loops
-- | into local scalar registers, guarded against 0-trip dereference.
module Phpurs.PhpPass.PropPromote.LicmProps
  ( hoistReadOnlyProps
  , peelLicmInits
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.BranchClean.TcoTemps (elimTcoTemps)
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

-- | Peel one-time `HoistCafs` LICM guards (`if (!$__phpurs_licm_k_init) { ... }`)
-- | out of TCO loops after peeling the leading 0-trip exit check, preserving exact
-- | 0-trip laziness and unlocking `ScalarInduction` on loops with hoisted calls.
peelLicmInits :: Array PhpExpr -> Array PhpExpr
peelLicmInits = go []
  where
  go before remaining = case A.uncons remaining of
    Nothing -> before
    Just { head, tail } -> case head of
      PhpLabel lbl | isTcoLoopLabel lbl ->
        case tryPeelLicm before lbl tail of
          Just res -> go (res.before' <> res.emitted) res.afterLoop
          Nothing -> go (A.snoc before head) tail
      PhpWhile cond body ->
        case tryPeelWhileLicm before cond body tail of
          Just emitted -> go (before <> emitted) tail
          Nothing -> go (A.snoc before (PhpWhile cond (peelLicmInits body))) tail
      other -> go (A.snoc before (mapSubBlocks peelLicmInits other)) tail

type LicmPeelRes =
  { before' :: Array PhpExpr
  , emitted :: Array PhpExpr
  , afterLoop :: Array PhpExpr
  }

tryPeelLicm :: Array PhpExpr -> String -> Array PhpExpr -> Maybe LicmPeelRes
tryPeelLicm before lbl tail = case A.unsnoc before of
  Just { init: init1, last: PhpAssign flagVar (PhpBoolean false) }
    | Just valVar <- String.stripSuffix (Pattern "_init") flagVar
    , isJust (String.stripPrefix (Pattern "__phpurs_licm_") valVar) ->
        case A.unsnoc init1 of
          Just { init: beforeInit, last: PhpAssign valVar2 PhpNull } | valVar2 == valVar -> do
            lastBackIdx <- A.findLastIndex (containsGoto lbl) tail
            let
              loopBody = A.take (lastBackIdx + 1) tail
              afterLoop = A.drop (lastBackIdx + 1) tail
              internalLabels = collectLabels loopBody
              protected = Set.insert lbl internalLabels
            if
              hasGotoTo protected before || hasGotoTo protected afterLoop
                || any (stmtMentionsVar flagVar) beforeInit
                || any (stmtMentionsVar flagVar) afterLoop
                || any (stmtMentionsVar valVar) beforeInit
                || any (stmtMentionsVar valVar) afterLoop then Nothing
            else peelOneLicm beforeInit valVar flagVar lbl internalLabels loopBody afterLoop
          _ -> Nothing
  _ -> Nothing

peelOneLicm
  :: Array PhpExpr
  -> String
  -> String
  -> String
  -> Set String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe LicmPeelRes
peelOneLicm beforeInit valVar flagVar lbl internalLabels loopBody afterLoop = do
  { head: exitIf, tail: restBody } <- A.uncons loopBody
  case exitIf of
    PhpIf _ exitBody [] | isExitOnlyBlock lbl internalLabels exitBody -> do
      guardIdx <- A.findIndex (isLicmGuard valVar flagVar) restBody
      let
        preGuard = A.take guardIdx restBody
        postGuard = A.drop (guardIdx + 1) restBody
      guardStmt <- A.index restBody guardIdx
      initExpr <- extractLicmExpr valVar flagVar guardStmt
      let
        modifiedBefore = Set.union (collectAssigned preGuard) (collectAssigned postGuard)
        exprVars = collectReadVars initExpr
      if
        stmtMentionsVar valVar exitIf || stmtMentionsVar flagVar exitIf
          || any (stmtMentionsVar flagVar) preGuard
          || any (stmtMentionsVar flagVar) postGuard
          || any (stmtMentionsVar valVar) preGuard
          || any isBranchOrExit preGuard
          || not (Set.isEmpty (Set.intersection modifiedBefore exprVars)) then Nothing
      else
        let
          cleanLoop = elimTcoTemps ([ PhpLabel lbl, exitIf ] <> preGuard <> postGuard)
          emitted = [ exitIf, PhpAssign valVar initExpr ] <> cleanLoop
        in
          Just { before': beforeInit, emitted, afterLoop }
    _ -> Nothing

isLicmGuard :: String -> String -> PhpExpr -> Boolean
isLicmGuard valVar flagVar stmt = isJust (extractLicmExpr valVar flagVar stmt)

extractLicmExpr :: String -> String -> PhpExpr -> Maybe PhpExpr
extractLicmExpr valVar flagVar = case _ of
  PhpIf (PhpUnaryOp "!" (PhpVar fv1))
    [ PhpAssign vv initExpr, PhpAssign fv2 (PhpBoolean true) ]
    [] | fv1 == flagVar && fv2 == flagVar && vv == valVar -> Just initExpr
  _ -> Nothing

tryPeelWhileLicm
  :: Array PhpExpr -> PhpExpr -> Array PhpExpr -> Array PhpExpr -> Maybe (Array PhpExpr)
tryPeelWhileLicm before cond body after
  | not (isPureCond cond) = Nothing
  | otherwise =
      let
        lbls = collectLabels body
      in
        if not (Set.isEmpty lbls) && (hasGotoTo lbls before || hasGotoTo lbls after) then Nothing
        else do
          guardIdx <- A.findIndex (isJust <<< extractNullLicmVar) body
          guardStmt <- A.index body guardIdx
          valVar <- extractNullLicmVar guardStmt
          let
            pre = A.take guardIdx body
            post = A.drop (guardIdx + 1) body
            restMod = Set.union (collectAssigned pre) (collectAssigned post)
            reads = Set.delete valVar (collectReadVars guardStmt)
          if
            any isBranchOrExit pre || any (stmtMentionsVar valVar) pre
              || Set.member valVar restMod
              || not (Set.isEmpty (Set.intersection restMod reads)) then Nothing
          else Just [ PhpIf cond [ guardStmt, PhpWhile cond (peelLicmInits (pre <> post)) ] [] ]

extractNullLicmVar :: PhpExpr -> Maybe String
extractNullLicmVar = case _ of
  PhpIf (PhpBinOp "===" (PhpVar v) PhpNull) t []
    | isJust (String.stripPrefix (Pattern "__phpurs_licm_") v) && not (A.null t) -> Just v
  _ -> Nothing

isBranchOrExit :: PhpExpr -> Boolean
isBranchOrExit = case _ of
  PhpIf _ _ _ -> true
  PhpWhile _ _ -> true
  PhpSwitch _ _ _ -> true
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpGoto _ -> true
  PhpLabel _ -> true
  _ -> false

collectAssigned :: Array PhpExpr -> Set String
collectAssigned = foldl go Set.empty
  where
  go acc = case _ of
    PhpAssign v rhs -> go (Set.insert v acc) rhs
    PhpAssignExpr (PhpVar v) rhs -> go (Set.insert v acc) rhs
    PhpUnset v -> Set.insert v acc
    other -> foldl go acc (localChildren other)

collectReadVars :: PhpExpr -> Set String
collectReadVars = go Set.empty
  where
  go acc = case _ of
    PhpVar v -> Set.insert v acc
    PhpFunction caps _ _ _ -> Set.union acc (Set.fromFoldable caps)
    PhpCompactFunction caps _ _ _ -> Set.union acc (Set.fromFoldable caps)
    other -> foldl go acc (localChildren other)
