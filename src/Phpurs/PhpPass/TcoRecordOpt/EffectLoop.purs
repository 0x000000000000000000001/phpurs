-- | General flat-record state scalarization for `Effect`/`ST` `tailRecM` loops
-- | (`tco_eff_loop_*`). Replaces per-iteration `(object)[...]` state allocations
-- | with scalar local variables (`__el_*`) and simultaneous-update staging temps
-- | (`__elt_*`, later eliminated when acyclic by `BranchClean.TcoTemps`).
module Phpurs.PhpPass.TcoRecordOpt.EffectLoop
  ( optimizeEffectLoops
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars, hasTryCatch, mentionsVar, stripRef)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks, mapChildren)
import Phpurs.PhpPass.TcoRecordOpt.Support (allocFreshOrDefault, hasLabel)

optimizeEffectLoops :: Array PhpExpr -> Array PhpExpr
optimizeEffectLoops stmts = scanAt 0 (map descendStmt stmts)

descendStmt :: PhpExpr -> PhpExpr
descendStmt stmt = case stmt of
  PhpIf _ _ _ -> mapBlocks optimizeEffectLoops stmt
  PhpWhile _ _ -> mapBlocks optimizeEffectLoops stmt
  PhpTryCatch _ _ _ -> mapBlocks optimizeEffectLoops stmt
  PhpSwitch _ _ _ -> mapBlocks optimizeEffectLoops stmt
  other -> descendExpr other

descendExpr :: PhpExpr -> PhpExpr
descendExpr = case _ of
  PhpFunction caps ps ret body -> PhpFunction caps ps ret (optimizeEffectLoops body)
  PhpCompactFunction caps ps ret body -> PhpCompactFunction caps ps ret (optimizeEffectLoops body)
  other -> mapChildren descendExpr other

scanAt :: Int -> Array PhpExpr -> Array PhpExpr
scanAt i stmts =
  if i + 3 >= A.length stmts then stmts
  else case tryScalarizeAt i stmts of
    Just next -> scanAt (i + 1) next
    Nothing -> scanAt (i + 1) stmts

tryScalarizeAt :: Int -> Array PhpExpr -> Maybe (Array PhpExpr)
tryScalarizeAt i stmts =
  case A.index stmts i, A.index stmts (i + 1), A.index stmts (i + 2) of
    Just (PhpAssign stateVar (PhpAssocArray initFields)),
    Just (PhpAssign resVar PhpNull),
    Just (PhpLabel loopLabel)
      | not (A.null initFields)
      , Just suffix <- String.stripPrefix (Pattern "tco_eff_loop_") loopLabel -> do
          let doneLabel = "tco_eff_done_" <> suffix
          doneIdx <- findLabelIndex doneLabel (i + 3) stmts
          let
            before = A.take i stmts
            loopBody = A.slice (i + 3) doneIdx stmts
            afterDone = A.drop (doneIdx + 1) stmts
            keys = map _.key initFields
            keySet = Set.fromFoldable keys
          if
            A.length (A.nub keys) /= A.length keys
              || any (mentionsVar stateVar) afterDone
              || hasTryCatch loopBody
              || any (hasLabel loopLabel) loopBody
              || not (checkBlockSafe loopLabel stateVar keys keySet loopBody) then Nothing
          else
            let
              used0 = allMentionedVars stmts
              alloc = allocScalarMap used0 stateVar keys
              initAssigns = A.mapMaybe
                (\f -> map (\sv -> PhpAssign sv f.value) (Map.lookup f.key alloc.scalarMap))
                initFields
              rewrittenBody =
                rewriteBlock alloc.used loopLabel stateVar alloc.scalarMap loopBody
            in
              Just
                ( before
                    <> initAssigns
                    <> [ PhpAssign resVar PhpNull, PhpLabel loopLabel ]
                    <> rewrittenBody
                    <> [ PhpLabel doneLabel ]
                    <> afterDone
                )
    _, _, _ -> Nothing

allocScalarMap
  :: Set String -> String -> Array String -> { scalarMap :: Map String String, used :: Set String }
allocScalarMap used0 stateVar = foldl step { scalarMap: Map.empty, used: used0 }
  where
  safeState = safeName stateVar
  step acc k =
    let
      sv = allocFreshOrDefault acc.used ("__el_" <> safeState <> "_" <> safeName k)
    in
      { scalarMap: Map.insert k sv acc.scalarMap, used: Set.insert sv acc.used }

findLabelIndex :: String -> Int -> Array PhpExpr -> Maybe Int
findLabelIndex label idx stmts = case A.index stmts idx of
  Nothing -> Nothing
  Just (PhpLabel l) | l == label -> Just idx
  Just _ -> findLabelIndex label (idx + 1) stmts

hasExactKeys :: Array String -> Array { key :: String, value :: PhpExpr } -> Boolean
hasExactKeys keys fields =
  A.length keys == A.length fields && all (\(Tuple k f) -> k == f.key) (A.zip keys fields)

checkBlockSafe
  :: String -> String -> Array String -> Set String -> Array PhpExpr -> Boolean
checkBlockSafe label stateVar keys keySet stmts = goCheckBlock 0
  where
  goCheckBlock idx = case A.index stmts idx of
    Nothing -> true
    Just stmt -> case stmt of
      PhpAssign v (PhpAssocArray nextFields)
        | v == stateVar ->
            case A.index stmts (idx + 1) of
              Just (PhpGoto l)
                | l == label
                , hasExactKeys keys nextFields
                , all (\f -> checkExprSafe stateVar keySet f.value) nextFields ->
                    goCheckBlock (idx + 2)
              _ -> false
      PhpAssign v _ | v == stateVar -> false
      _ -> checkStmtSafe label stateVar keys keySet stmt && goCheckBlock (idx + 1)

checkStmtSafe
  :: String -> String -> Array String -> Set String -> PhpExpr -> Boolean
checkStmtSafe label stateVar keys keySet = case _ of
  PhpAssign _ rhs -> checkExprSafe stateVar keySet rhs
  PhpAssignExpr lhs rhs ->
    not (mentionsVar stateVar lhs) && checkExprSafe stateVar keySet rhs
  PhpUnset v -> v /= stateVar
  PhpIf c t e ->
    checkExprSafe stateVar keySet c
      && checkBlockSafe label stateVar keys keySet t
      && checkBlockSafe label stateVar keys keySet e
  PhpWhile c b ->
    checkExprSafe stateVar keySet c && checkBlockSafe label stateVar keys keySet b
  PhpSwitch s cs md ->
    checkExprSafe stateVar keySet s
      && all
        ( \c -> all (checkExprSafe stateVar keySet) c.matchCases && checkBlockSafe label stateVar
            keys
            keySet
            c.stmts
        )
        cs
      && case md of
        Just d -> checkBlockSafe label stateVar keys keySet d
        Nothing -> true
  PhpReturn e -> checkExprSafe stateVar keySet e
  PhpThrow e -> checkExprSafe stateVar keySet e
  other -> checkExprSafe stateVar keySet other

checkExprSafe :: String -> Set String -> PhpExpr -> Boolean
checkExprSafe stateVar keySet = go
  where
  rawPat = Pattern ("$" <> safeName stateVar)
  go = case _ of
    PhpPropertyAccess (PhpVar v) k | v == stateVar -> Set.member k keySet
    PhpRecordAccess (PhpVar v) k | v == stateVar -> Set.member k keySet
    PhpVar v -> v /= stateVar
    PhpUnset v -> v /= stateVar
    PhpRaw s -> not (String.contains rawPat s)
    PhpFunction caps _ _ _ -> not (any (\c -> stripRef c == stateVar) caps)
    PhpCompactFunction caps _ _ _ -> not (any (\c -> stripRef c == stateVar) caps)
    other -> all go (localChildren other)

rewriteBlock
  :: Set String -> String -> String -> Map String String -> Array PhpExpr -> Array PhpExpr
rewriteBlock used label stateVar scalarMap stmts = goRewrite 0 []
  where
  goRewrite idx acc = case A.index stmts idx of
    Nothing -> acc
    Just stmt -> case stmt of
      PhpAssign v (PhpAssocArray nextFields)
        | v == stateVar
        , Just (PhpGoto l) <- A.index stmts (idx + 1)
        , l == label ->
            let
              jumpStmts = emitScalarJump used label stateVar scalarMap nextFields
            in
              goRewrite (idx + 2) (acc <> jumpStmts)
      _ -> goRewrite (idx + 1) (A.snoc acc (rewriteStmt used label stateVar scalarMap stmt))

emitScalarJump
  :: Set String
  -> String
  -> String
  -> Map String String
  -> Array { key :: String, value :: PhpExpr }
  -> Array PhpExpr
emitScalarJump used label stateVar scalarMap nextFields =
  let
    updates = A.mapMaybe
      ( \f -> case Map.lookup f.key scalarMap of
          Nothing -> Nothing
          Just sv ->
            let
              rhs' = rewriteExpr stateVar scalarMap f.value
            in
              if rhs' == PhpVar sv then Nothing else Just { sv, rhs: rhs' }
      )
      nextFields
    safeState = safeName stateVar
    -- Emit `__elt_*` staging temps recognized by `BranchClean.TcoTemps`.
    stages = A.mapWithIndex
      ( \k u ->
          let
            tmp = allocFreshOrDefault used ("__elt_" <> safeState <> "_" <> show k)
          in
            { tmp, sv: u.sv, rhs: u.rhs }
      )
      updates
    saveStmts = map (\s -> PhpAssign s.tmp s.rhs) stages
    assignStmts = map (\s -> PhpAssign s.sv (PhpVar s.tmp)) stages
  in
    saveStmts <> assignStmts <> [ PhpGoto label ]

rewriteStmt :: Set String -> String -> String -> Map String String -> PhpExpr -> PhpExpr
rewriteStmt used label stateVar scalarMap = case _ of
  PhpIf c t e ->
    PhpIf (rewriteExpr stateVar scalarMap c)
      (rewriteBlock used label stateVar scalarMap t)
      (rewriteBlock used label stateVar scalarMap e)
  PhpWhile c b ->
    PhpWhile (rewriteExpr stateVar scalarMap c) (rewriteBlock used label stateVar scalarMap b)
  PhpSwitch s cs md ->
    PhpSwitch (rewriteExpr stateVar scalarMap s)
      ( map
          ( \c ->
              { matchCases: map (rewriteExpr stateVar scalarMap) c.matchCases
              , stmts: rewriteBlock used label stateVar scalarMap c.stmts
              }
          )
          cs
      )
      (map (rewriteBlock used label stateVar scalarMap) md)
  other -> rewriteExpr stateVar scalarMap other

rewriteExpr :: String -> Map String String -> PhpExpr -> PhpExpr
rewriteExpr stateVar scalarMap expr = case expr of
  PhpPropertyAccess (PhpVar v) k | v == stateVar -> case Map.lookup k scalarMap of
    Just sv -> PhpVar sv
    Nothing -> expr
  PhpRecordAccess (PhpVar v) k | v == stateVar -> case Map.lookup k scalarMap of
    Just sv -> PhpVar sv
    Nothing -> expr
  fn@(PhpFunction _ _ _ _) -> fn
  fn@(PhpCompactFunction _ _ _ _) -> fn
  other -> mapChildren (rewriteExpr stateVar scalarMap) other
