-- | Loop-safety and array-handle aliasing analyses for
-- | `Phpurs.PhpPass.StArrayHoist`.
module Phpurs.PhpPass.StArrayHoist.Analyze
  ( HoistPlan
  , PlainLenPlan
  , StRefPlan
  , analyzeLoopArrays
  , matchBoxedPushRaw
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (isExitOnlyBlock)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren)

type StRefPlan =
  { var :: String
  , refVar :: String
  , lenVar :: Maybe String
  }

type PlainLenPlan =
  { var :: String
  , lenVar :: String
  }

type HoistPlan =
  { stRefs :: Array StRefPlan
  , plainLens :: Array PlainLenPlan
  }

type ScanState =
  { assigned :: Set String
  , rawStrings :: Array String
  , stRead :: Set String
  , stWrite :: Set String
  , stPushSafe :: Set String
  , stCount :: Set String
  , stBad :: Set String
  , stUnguardedWrite :: Set String
  , plainCount :: Set String
  , plainUnguardedWrite :: Set String
  }

type BoundsGuard = Tuple String PhpExpr

type ScanCtx =
  { loopLabel :: String
  , internalLabels :: Set String
  , stGuards :: Array BoundsGuard
  , plainGuards :: Array BoundsGuard
  }

emptyScan :: ScanState
emptyScan =
  { assigned: Set.empty
  , rawStrings: []
  , stRead: Set.empty
  , stWrite: Set.empty
  , stPushSafe: Set.empty
  , stCount: Set.empty
  , stBad: Set.empty
  , stUnguardedWrite: Set.empty
  , plainCount: Set.empty
  , plainUnguardedWrite: Set.empty
  }

-- | Match the compiler-generated boxed `STArray` push LHS `($<safeVar>)->{'value'}[]`.
matchBoxedPushRaw :: String -> Maybe String
matchBoxedPushRaw raw = do
  rest <- String.stripPrefix (Pattern "($") raw
  sv <- String.stripSuffix (Pattern ")->{'value'}[]") rest
  if sv == "" || String.contains (Pattern " ") sv then Nothing else Just sv

-- | Analyze a hoist-safe loop body for loop-invariant `STArray` handles and
-- | constant-length plain arrays.
analyzeLoopArrays :: Set String -> String -> Set String -> Array PhpExpr -> HoistPlan
analyzeLoopArrays existingVars loopLabel internalLabels stmts =
  let
    ctx = { loopLabel, internalLabels, stGuards: [], plainGuards: [] }
    st = scanBlock ctx emptyScan stmts
    rwCandidates = Set.union st.stRead st.stWrite
    rwSafe = Set.map safeName rwCandidates
    pushOnlyCandidates = Set.filter (\sv -> safeName sv == sv && not (Set.member sv rwSafe))
      st.stPushSafe
    stCandidates = Set.toUnfoldable (Set.union rwCandidates pushOnlyCandidates) :: Array String
    stRefs = A.mapMaybe (buildStRef existingVars st) stCandidates
    stVarSet = Set.fromFoldable (map _.var stRefs)
    plainCandidates = Set.toUnfoldable st.plainCount :: Array String
    plainLens = A.mapMaybe (buildPlainLen existingVars stVarSet st) plainCandidates
  in
    { stRefs, plainLens }

buildStRef :: Set String -> ScanState -> String -> Maybe StRefPlan
buildStRef existingVars st v =
  let
    sv = safeName v
    refVar = "__st_r_" <> sv
    lenName = "__st_l_" <> sv
    rawHit = any (String.contains (Pattern ("$" <> sv))) st.rawStrings
    pushed = Set.member sv st.stPushSafe
    assignedSafe = any (\a -> safeName a == sv) st.assigned
    badSafe = any (\b -> safeName b == sv) st.stBad
    canHoistLen = Set.member v st.stCount
      && not pushed
      && not (Set.member v st.stUnguardedWrite)
      && not (Set.member lenName existingVars)
  in
    if
      Set.member v st.assigned || assignedSafe || Set.member v st.stBad || badSafe || rawHit
        || Set.member refVar existingVars then Nothing
    else Just { var: v, refVar, lenVar: if canHoistLen then Just lenName else Nothing }

buildPlainLen :: Set String -> Set String -> ScanState -> String -> Maybe PlainLenPlan
buildPlainLen existingVars stVarSet st xs =
  let
    sxs = safeName xs
    lenVar = "__arr_l_" <> sxs
    rawHit = any (String.contains (Pattern ("$" <> sxs))) st.rawStrings
  in
    if
      Set.member xs stVarSet || Set.member xs st.assigned
        || Set.member xs st.plainUnguardedWrite
        || rawHit
        || Set.member lenVar existingVars then Nothing
    else Just { var: xs, lenVar }

scanBlock :: ScanCtx -> ScanState -> Array PhpExpr -> ScanState
scanBlock ctx = foldl (scanExpr ctx)

scanExpr :: ScanCtx -> ScanState -> PhpExpr -> ScanState
scanExpr ctx acc = case _ of
  PhpAssign v rhs -> scanExpr ctx (acc { assigned = Set.insert v acc.assigned }) rhs
  PhpUnset v -> acc { assigned = Set.insert v acc.assigned }
  PhpRaw s -> acc { rawStrings = A.snoc acc.rawStrings s }
  PhpAssignExpr (PhpRaw raw) rhs | Just sv <- matchBoxedPushRaw raw ->
    scanExpr ctx (acc { stPushSafe = Set.insert sv acc.stPushSafe }) rhs
  PhpAssignExpr (PhpVar v) rhs -> scanExpr ctx (acc { assigned = Set.insert v acc.assigned }) rhs
  PhpAssignExpr (PhpArrayIndex (PhpPropertyAccess (PhpVar v) "value") idx) rhs ->
    let
      unguarded =
        if A.elem (Tuple v idx) ctx.stGuards then acc.stUnguardedWrite
        else Set.insert v acc.stUnguardedWrite
    in
      scanBlock ctx (acc { stWrite = Set.insert v acc.stWrite, stUnguardedWrite = unguarded })
        [ idx, rhs ]
  PhpAssignExpr (PhpArrayIndex (PhpVar xs) idx) rhs ->
    let
      unguarded =
        if A.elem (Tuple xs idx) ctx.plainGuards then acc.plainUnguardedWrite
        else Set.insert xs acc.plainUnguardedWrite
    in
      scanBlock ctx (acc { plainUnguardedWrite = unguarded }) [ idx, rhs ]
  PhpArrayIndex (PhpPropertyAccess (PhpVar v) "value") idx ->
    scanExpr ctx (acc { stRead = Set.insert v acc.stRead }) idx
  PhpNamedCall name [ PhpPropertyAccess (PhpVar v) "value" ]
    | name == "\\count" || name == "count" -> acc { stCount = Set.insert v acc.stCount }
  PhpNamedCall name [ PhpVar xs ]
    | name == "\\count" || name == "count" -> acc { plainCount = Set.insert xs acc.plainCount }
  PhpVar v -> acc { stBad = Set.insert v acc.stBad }
  PhpIf cond t e -> scanIf ctx acc cond t e
  other -> scanBlock ctx acc (localChildren other)

scanIf :: ScanCtx -> ScanState -> PhpExpr -> Array PhpExpr -> Array PhpExpr -> ScanState
scanIf ctx acc cond t e =
  let
    accC = scanExpr ctx acc cond
    guards = extractBoundsGuards cond
    thenCtx = ctx
      { stGuards = ctx.stGuards <> guards.st, plainGuards = ctx.plainGuards <> guards.plain }
    accT =
      if isExitOnlyBlock ctx.loopLabel ctx.internalLabels t then accC
      else scanBlock thenCtx accC t
  in
    if isExitOnlyBlock ctx.loopLabel ctx.internalLabels e then accT
    else scanBlock ctx accT e

extractBoundsGuards :: PhpExpr -> { st :: Array BoundsGuard, plain :: Array BoundsGuard }
extractBoundsGuards = case _ of
  PhpBinOp "&&" (PhpBinOp ">=" idx1 (PhpInt 0)) (PhpBinOp "<" idx2 (PhpNamedCall name [ target ]))
    | (name == "\\count" || name == "count") && idx1 == idx2 ->
        case target of
          PhpPropertyAccess (PhpVar v) "value" -> { st: [ Tuple v idx1 ], plain: [] }
          PhpVar xs -> { st: [], plain: [ Tuple xs idx1 ] }
          _ -> { st: [], plain: [] }
  PhpBinOp "&&" a b ->
    let
      ga = extractBoundsGuards a
      gb = extractBoundsGuards b
    in
      { st: ga.st <> gb.st, plain: ga.plain <> gb.plain }
  _ -> { st: [], plain: [] }
