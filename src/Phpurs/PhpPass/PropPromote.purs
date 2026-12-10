-- | General loop-invariant non-aliasing object property register promotion
-- | and one-time `TcoRecordOpt` clone peeling for call-free TCO loops.
module Phpurs.PhpPass.PropPromote
  ( optimize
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
import Phpurs.PhpAst (PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.PropPromote.LicmAdt (hoistTcoAdtProps)
import Phpurs.PhpPass.PropPromote.LicmProps (hoistReadOnlyProps, peelLicmInits)
import Phpurs.PhpPass.StArrayHoist.Analyze
  ( allMentionedVars
  , collectLabels
  , containsGoto
  , hasGotoTo
  , isExitOnlyBlock
  , isHoistSafeLoop
  , isTcoLoopLabel
  )
import Phpurs.PhpPass.StArrayHoist.Fold (stmtMentionsVar)

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map (\d -> d { expression = transformTop d.expression }) file.decls }

transformTop :: PhpExpr -> PhpExpr
transformTop = case _ of
  PhpNativeFunction n a r b -> PhpNativeFunction n a r (processBody b)
  PhpPrivateFunction n a r b -> PhpPrivateFunction n a r (processBody b)
  PhpUncurriedFunction n a r b -> PhpUncurriedFunction n a r (processBody b)
  PhpCompactLoop n a r b -> PhpCompactLoop n a r (processBody b)
  PhpGlobalAssign n rhs -> PhpGlobalAssign n (transformNested rhs)
  other -> transformNested other

transformNested :: PhpExpr -> PhpExpr
transformNested = case _ of
  PhpFunction c a r b -> PhpFunction c a r (processBody b)
  PhpCompactFunction c a r b -> PhpCompactFunction c a r (processBody b)
  other -> mapChildren transformNested other

processBody :: Array PhpExpr -> Array PhpExpr
processBody stmts0 =
  let
    peeled = peelLicmInits (peelClonesInBlock (map transformNested stmts0))
    hoisted0 = hoistReadOnlyProps (allMentionedVars peeled) peeled
    hoisted = hoistTcoAdtProps (allMentionedVars hoisted0) hoisted0
  in
    promoteInBlock (allMentionedVars hoisted) hoisted

-- | Sub-pass 1: Peel one-time `if (!$__owned) { $obj = clone $rec; $__owned = true; }`
-- | out of `TcoRecordOpt.InPlace` loops after peeling the 0-trip exit check.
peelClonesInBlock :: Array PhpExpr -> Array PhpExpr
peelClonesInBlock = go []
  where
  go before remaining = case A.uncons remaining of
    Nothing -> before
    Just { head, tail } -> case head of
      PhpLabel lbl | isTcoLoopLabel lbl ->
        case tryPeelOwnedClone before lbl tail of
          Just res -> go (res.before' <> res.emitted) res.afterLoop
          Nothing -> go (A.snoc before head) tail
      other -> go (A.snoc before (mapSubBlocks peelClonesInBlock other)) tail

type PromoteResult =
  { existing :: Set String, emitted :: Array PhpExpr, afterLoop :: Array PhpExpr }

type PeelResult = { before' :: Array PhpExpr, emitted :: Array PhpExpr, afterLoop :: Array PhpExpr }

tryPeelOwnedClone :: Array PhpExpr -> String -> Array PhpExpr -> Maybe PeelResult
tryPeelOwnedClone before lbl tail = case A.unsnoc before of
  Just { init: beforeInit, last: PhpAssign ownedVar (PhpBoolean false) }
    | isJust (String.stripPrefix (Pattern "__owned_") ownedVar) -> do
        lastBackIdx <- A.findLastIndex (containsGoto lbl) tail
        let
          loopBody = A.take (lastBackIdx + 1) tail
          afterLoop = A.drop (lastBackIdx + 1) tail
          internalLabels = collectLabels loopBody
          protected = Set.insert lbl internalLabels
        if
          hasGotoTo protected before || hasGotoTo protected afterLoop
            || any (stmtMentionsVar ownedVar) beforeInit
            || any (stmtMentionsVar ownedVar) afterLoop then Nothing
        else matchOwnedLoopBody beforeInit ownedVar lbl internalLabels loopBody afterLoop
  _ -> Nothing

matchOwnedLoopBody
  :: Array PhpExpr
  -> String
  -> String
  -> Set String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe PeelResult
matchOwnedLoopBody beforeInit ownedVar lbl internalLabels loopBody afterLoop = do
  { head: exitIf, tail: rest1 } <- A.uncons loopBody
  { head: cloneIf, tail: restBody } <- A.uncons rest1
  case exitIf, cloneIf of
    PhpIf _ exitBody [],
    PhpIf (PhpUnaryOp "!" (PhpVar ov1))
      [ PhpAssign objVar (PhpClone (PhpVar recVar)), PhpAssign ov2 (PhpBoolean true) ]
      [ PhpAssign objVar2 (PhpVar recVar2) ]
      | isExitOnlyBlock lbl internalLabels exitBody
      , ov1 == ownedVar && ov2 == ownedVar
      , objVar == objVar2 && recVar == recVar2 && objVar /= recVar
      , not (stmtMentionsVar ownedVar exitIf) && not (stmtMentionsVar objVar exitIf)
      , not (any (stmtMentionsVar ownedVar) restBody)
      , not (any (varAssigned objVar) restBody)
      , not (any (stmtMentionsVar objVar) afterLoop)
      , not (any (\s -> recReassignedOther recVar objVar s) restBody) ->
          let
            restBody' = dropSelfAssign recVar (map (substVar objVar recVar) restBody)
            emitted =
              [ exitIf
              , PhpAssign recVar (PhpClone (PhpVar recVar))
              , PhpLabel lbl
              , exitIf
              ] <> restBody'
          in
            Just { before': beforeInit, emitted, afterLoop }
    _, _ -> Nothing

varAssigned :: String -> PhpExpr -> Boolean
varAssigned target = go
  where
  go = case _ of
    PhpAssign v rhs -> v == target || go rhs
    PhpAssignExpr (PhpVar v) rhs -> v == target || go rhs
    PhpUnset v -> v == target
    other -> any go (localChildren other)

recReassignedOther :: String -> String -> PhpExpr -> Boolean
recReassignedOther recVar objVar = go
  where
  go = case _ of
    PhpAssign v (PhpVar rhs) | v == recVar && rhs == objVar -> false
    PhpAssign v rhs -> v == recVar || go rhs
    PhpAssignExpr (PhpVar v) rhs -> v == recVar || go rhs
    PhpUnset v -> v == recVar
    other -> any go (localChildren other)

substVar :: String -> String -> PhpExpr -> PhpExpr
substVar old new = go
  where
  go = case _ of
    PhpVar v | v == old -> PhpVar new
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren go other

dropSelfAssign :: String -> Array PhpExpr -> Array PhpExpr
dropSelfAssign recVar = A.mapMaybe keep
  where
  keep = case _ of
    PhpAssign v (PhpVar rhs) | v == recVar && rhs == recVar -> Nothing
    other -> Just (mapSubBlocks (dropSelfAssign recVar) other)

-- | Sub-pass 2: Promote properties of a single non-aliasing invariant object
-- | across a call-free TCO loop into local scalar registers, with writeback on exit.
promoteInBlock :: Set String -> Array PhpExpr -> Array PhpExpr
promoteInBlock existing0 = go existing0 []
  where
  go existing before remaining = case A.uncons remaining of
    Nothing -> before
    Just { head, tail } -> case head of
      PhpLabel lbl | isTcoLoopLabel lbl ->
        case tryPromoteLoop existing before lbl tail of
          Just res -> go res.existing (before <> res.emitted) res.afterLoop
          Nothing -> go existing (A.snoc before head) tail
      other -> go existing (A.snoc before (mapSubBlocks (promoteInBlock existing) other)) tail

type PropSlot =
  { prop :: String
  , regVar :: String
  , isRecord :: Boolean
  , needsInit :: Boolean
  }

tryPromoteLoop :: Set String -> Array PhpExpr -> String -> Array PhpExpr -> Maybe PromoteResult
tryPromoteLoop existing before lbl tail = do
  lastBackIdx <- A.findLastIndex (containsGoto lbl) tail
  let
    loopBody = A.take (lastBackIdx + 1) tail
    afterLoop = A.drop (lastBackIdx + 1) tail
    internalLabels = collectLabels loopBody
    protected = Set.insert lbl internalLabels
  if
    hasGotoTo protected before || hasGotoTo protected afterLoop
      || not (isHoistSafeLoop lbl internalLabels loopBody)
      || not (hasLoopTerminator loopBody)
      || any hasWhileOrRaw loopBody then Nothing
  else case A.uncons loopBody of
    Just { head: exitIf@(PhpIf exitCond exitBody []), tail: restBody }
      | isExitOnlyBlock lbl internalLabels exitBody -> do
          plan <- analyzeSingleObject existing lbl internalLabels exitCond restBody
          Just (emitPromoted existing plan lbl internalLabels exitIf restBody afterLoop)
    _ -> Nothing

hasLoopTerminator :: Array PhpExpr -> Boolean
hasLoopTerminator stmts = case A.last stmts of
  Just (PhpGoto _) -> true
  Just (PhpReturn _) -> true
  Just (PhpThrow _) -> true
  _ -> false

hasWhileOrRaw :: PhpExpr -> Boolean
hasWhileOrRaw = case _ of
  PhpWhile _ _ -> true
  PhpRaw _ -> true
  other -> any hasWhileOrRaw (localChildren other)

type PropScan =
  { objects :: Set String
  , badObjects :: Set String
  , assigned :: Set String
  , written :: Map String Boolean -- prop -> isRecord
  , readProps :: Set String
  }

emptyPropScan :: PropScan
emptyPropScan =
  { objects: Set.empty
  , badObjects: Set.empty
  , assigned: Set.empty
  , written: Map.empty
  , readProps: Set.empty
  }

analyzeSingleObject
  :: Set String
  -> String
  -> Set String
  -> PhpExpr
  -> Array PhpExpr
  -> Maybe { obj :: String, slots :: Array PropSlot }
analyzeSingleObject existing lbl internalLabels exitCond restBody =
  let
    st = foldl (scanPropStmt lbl internalLabels) emptyPropScan restBody
    uncond = collectUncondWrites restBody
  in
    case Set.toUnfoldable st.objects :: Array String of
      [ obj ]
        | not (Set.member obj st.badObjects)
        , not (Set.member obj st.assigned)
        , not (stmtMentionsVar obj exitCond)
        , not (Map.isEmpty st.written) ->
            let
              entries = Map.toUnfoldable st.written :: Array (Tuple String Boolean)
              mkSlot (Tuple prop isRec) =
                let
                  regVar = "__pp_" <> safeName obj <> "_" <> safeName prop
                  needsInit = Set.member prop st.readProps || not (Set.member prop uncond)
                in
                  if Set.member regVar existing then Nothing
                  else Just { prop, regVar, isRecord: isRec, needsInit }
            in
              case A.mapMaybe mkSlot entries of
                slots | A.length slots == A.length entries -> Just { obj, slots }
                _ -> Nothing
      _ -> Nothing

collectUncondWrites :: Array PhpExpr -> Set String
collectUncondWrites = go Set.empty
  where
  go acc stmts = case A.uncons stmts of
    Nothing -> acc
    Just { head, tail } -> case head of
      PhpAssignExpr (PhpPropertyAccess (PhpVar _) p) _ -> go (Set.insert p acc) tail
      PhpAssignExpr (PhpRecordAccess (PhpVar _) p) _ -> go (Set.insert p acc) tail
      PhpAssign _ _ -> go acc tail
      _ -> acc

scanPropStmt :: String -> Set String -> PropScan -> PhpExpr -> PropScan
scanPropStmt lbl internalLabels = go
  where
  recordWrite obj prop isRec acc rhs =
    go (acc { objects = Set.insert obj acc.objects, written = Map.insert prop isRec acc.written })
      rhs
  go acc = case _ of
    PhpAssign v rhs -> go (acc { assigned = Set.insert v acc.assigned }) rhs
    PhpUnset v -> acc { assigned = Set.insert v acc.assigned }
    PhpAssignExpr (PhpVar v) rhs -> go (acc { assigned = Set.insert v acc.assigned }) rhs
    PhpAssignExpr (PhpPropertyAccess (PhpVar obj) prop) rhs -> recordWrite obj prop false acc rhs
    PhpAssignExpr (PhpRecordAccess (PhpVar obj) prop) rhs -> recordWrite obj prop true acc rhs
    PhpArrayIndex (PhpPropertyAccess (PhpVar obj) _) idx ->
      go (acc { badObjects = Set.insert obj acc.badObjects }) idx
    PhpArrayIndex (PhpRecordAccess (PhpVar obj) _) idx ->
      go (acc { badObjects = Set.insert obj acc.badObjects }) idx
    PhpNamedCall _ [ PhpPropertyAccess (PhpVar obj) _ ] ->
      acc { badObjects = Set.insert obj acc.badObjects }
    PhpPropertyAccess (PhpVar obj) prop ->
      acc { objects = Set.insert obj acc.objects, readProps = Set.insert prop acc.readProps }
    PhpRecordAccess (PhpVar obj) prop ->
      acc { objects = Set.insert obj acc.objects, readProps = Set.insert prop acc.readProps }
    PhpVar v -> acc { badObjects = Set.insert v acc.badObjects }
    PhpPropertyAccess inner _ -> go acc inner
    PhpRecordAccess inner _ -> go acc inner
    PhpIf cond t e ->
      let
        acc1 = go acc cond
        acc2 = if isExitOnlyBlock lbl internalLabels t then acc1 else foldl go acc1 t
      in
        if isExitOnlyBlock lbl internalLabels e then acc2 else foldl go acc2 e
    other -> foldl go acc (localChildren other)

mkPropAccess :: String -> PropSlot -> PhpExpr
mkPropAccess obj s =
  if s.isRecord then PhpRecordAccess (PhpVar obj) s.prop
  else PhpPropertyAccess (PhpVar obj) s.prop

emitPromoted
  :: Set String
  -> { obj :: String, slots :: Array PropSlot }
  -> String
  -> Set String
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> PromoteResult
emitPromoted existing plan lbl internalLabels exitIf restBody afterLoop =
  let
    propMap = Map.fromFoldable (map (\s -> Tuple s.prop s.regVar) plan.slots)
    inits = map
      (\s -> PhpAssign s.regVar (if s.needsInit then mkPropAccess plan.obj s else PhpNull))
      plan.slots
    writebacks = map (\s -> PhpAssignExpr (mkPropAccess plan.obj s) (PhpVar s.regVar)) plan.slots
    exitIfWithWb = case exitIf of
      PhpIf cond body [] -> PhpIf cond (writebacks <> body) []
      other -> other
    rest' = rewritePromotedStmts plan.obj propMap writebacks lbl internalLabels restBody
    newVars = Set.fromFoldable (map _.regVar plan.slots)
    emitted = [ exitIf ] <> inits <> [ PhpLabel lbl, exitIfWithWb ] <> rest'
  in
    { existing: Set.union existing newVars, emitted, afterLoop }

rewritePromotedStmts
  :: String
  -> Map String String
  -> Array PhpExpr
  -> String
  -> Set String
  -> Array PhpExpr
  -> Array PhpExpr
rewritePromotedStmts obj propMap writebacks lbl internalLabels = A.concatMap goStmt
  where
  goStmt stmt = case stmt of
    PhpReturn _ -> writebacks <> [ stmt ]
    PhpThrow _ -> writebacks <> [ stmt ]
    PhpGoto target | target /= lbl && not (Set.member target internalLabels) ->
      writebacks <> [ stmt ]
    PhpIf cond t e ->
      let
        cond' = goExpr cond
        t' =
          if isExitOnlyBlock lbl internalLabels t then writebacks <> t
          else rewritePromotedStmts obj propMap writebacks lbl internalLabels t
        e' =
          if isExitOnlyBlock lbl internalLabels e then writebacks <> e
          else rewritePromotedStmts obj propMap writebacks lbl internalLabels e
      in
        [ PhpIf cond' t' e' ]
    other -> [ goExpr other ]
  goExpr = case _ of
    PhpAssignExpr (PhpPropertyAccess (PhpVar o) p) rhs
      | o == obj, Just reg <- Map.lookup p propMap -> PhpAssign reg (goExpr rhs)
    PhpAssignExpr (PhpRecordAccess (PhpVar o) p) rhs
      | o == obj, Just reg <- Map.lookup p propMap -> PhpAssign reg (goExpr rhs)
    PhpPropertyAccess (PhpVar o) p
      | o == obj, Just reg <- Map.lookup p propMap -> PhpVar reg
    PhpRecordAccess (PhpVar o) p
      | o == obj, Just reg <- Map.lookup p propMap -> PhpVar reg
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren goExpr other

mapSubBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapSubBlocks f = case _ of
  PhpIf cond t e -> PhpIf cond (f t) (f e)
  PhpWhile cond body -> PhpWhile cond (f body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (f tryB) errVar (f catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = f c.stmts }) cases) (map f mbDef)
  other -> other
