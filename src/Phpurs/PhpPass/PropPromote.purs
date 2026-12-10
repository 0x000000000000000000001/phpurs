-- | General loop-invariant non-aliasing object property register promotion,
-- | read-only record/ADT LICM, and one-time `TcoRecordOpt` clone peeling for
-- | call-free TCO loops.
module Phpurs.PhpPass.PropPromote
  ( optimize
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis
  ( SingleEntryLoop
  , allMentionedVars
  , blockTerminates
  , isExitOnlyBlock
  , isHoistSafeLoop
  , mentionsVar
  , sliceSingleEntryTcoLoop
  )
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks, mapChildren, mapFunctionBodies)
import Phpurs.PhpPass.PropPromote.LicmAdt (hoistTcoAdtProps)
import Phpurs.PhpPass.PropPromote.LicmProps (hoistReadOnlyProps)
import Phpurs.PhpPass.PropPromote.PeelClones (peelClonesInBlock)
import Phpurs.PhpPass.PropPromote.PeelLicm (peelLicmInits)

optimize :: PhpFile -> PhpFile
optimize file =
  file
    { decls = map (\d -> d { expression = mapFunctionBodies processBody d.expression }) file.decls }

processBody :: Array PhpExpr -> Array PhpExpr
processBody stmts0 =
  let
    peeled = peelLicmInits (peelClonesInBlock stmts0)
    existing0 = allMentionedVars peeled
    ro = hoistReadOnlyProps existing0 peeled
    adt = hoistTcoAdtProps ro.existing ro.stmts
  in
    promoteInBlock adt.existing adt.stmts

-- | Promote properties of a single non-aliasing invariant object across a
-- | call-free TCO loop into local scalar registers, with writeback on exit.
promoteInBlock :: Set String -> Array PhpExpr -> Array PhpExpr
promoteInBlock existing0 stmts0 = go existing0 [] 0 stmts0
  where
  go existing before i stmts
    | i >= A.length stmts = before
    | Just loop <- sliceSingleEntryTcoLoop i stmts
    , Just res <- tryPromoteLoop existing loop =
        go res.existing (before <> res.emitted) 0 loop.suffix
    | otherwise = case A.index stmts i of
        Just stmt ->
          go existing (A.snoc before (mapBlocks (promoteInBlock existing) stmt)) (i + 1) stmts
        Nothing -> before

type PromoteResult =
  { existing :: Set String
  , emitted :: Array PhpExpr
  }

type PropSlot =
  { prop :: String
  , regVar :: String
  , isRecord :: Boolean
  , needsInit :: Boolean
  }

tryPromoteLoop :: Set String -> SingleEntryLoop -> Maybe PromoteResult
tryPromoteLoop existing loop =
  if
    not (isHoistSafeLoop loop.label loop.internalLabels loop.body)
      || not (blockTerminates loop.body)
      || any hasWhileOrRaw loop.body then Nothing
  else case A.uncons loop.body of
    Just { head: exitIf@(PhpIf exitCond exitBody []), tail: restBody }
      | isExitOnlyBlock loop.label loop.internalLabels exitBody -> do
          plan <- analyzeSingleObject existing loop.label loop.internalLabels exitCond restBody
          Just (emitPromoted existing plan loop.label loop.internalLabels exitIf restBody)
    _ -> Nothing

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
        , not (mentionsVar obj exitCond)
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
    -- Guard against 1-arg PHP by-reference builtins (e.g. `\sort`, `\array_pop`)
    -- mutating a property slot in place.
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
  -> PromoteResult
emitPromoted existing plan lbl internalLabels exitIf restBody =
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
    { existing: Set.union existing newVars, emitted }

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
