-- | Loop-safety and array-handle aliasing analyses for
-- | `Phpurs.PhpPass.StArrayHoist`.
module Phpurs.PhpPass.StArrayHoist.Analyze
  ( HoistPlan
  , PlainLenPlan
  , StRefPlan
  , allMentionedVars
  , analyzeLoopArrays
  , collectLabels
  , containsGoto
  , hasGotoTo
  , hasLocalLabel
  , isExitOnlyBlock
  , isHoistSafeLoop
  , isSafePurePhpBuiltin
  , isTcoLoopLabel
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

isTcoLoopLabel :: String -> Boolean
isTcoLoopLabel lbl =
  String.contains (Pattern "tco_loop_") lbl
    || String.contains (Pattern "tco_eff_loop_") lbl

isSafePurePhpBuiltin :: String -> Boolean
isSafePurePhpBuiltin name = Set.member name safePurePhpBuiltins

safePurePhpBuiltins :: Set String
safePurePhpBuiltins = Set.fromFoldable
  [ "\\count"
  , "count"
  , "\\intdiv"
  , "\\abs"
  , "\\min"
  , "\\max"
  , "\\floor"
  , "\\ceil"
  , "\\round"
  , "\\sqrt"
  , "\\strlen"
  , "\\ord"
  , "\\chr"
  , "\\is_int"
  , "\\is_float"
  , "\\is_string"
  , "\\is_bool"
  , "\\is_array"
  , "\\is_nan"
  , "\\is_infinite"
  , "\\fmod"
  , "\\pow"
  , "\\sin"
  , "\\cos"
  , "\\tan"
  , "\\log"
  , "\\exp"
  , "\\atan2"
  , "\\mb_strlen"
  , "\\strpos"
  , "\\substr"
  ]

collectLabels :: Array PhpExpr -> Set String
collectLabels = foldl go Set.empty
  where
  go acc = case _ of
    PhpLabel l -> Set.insert l acc
    other -> foldl go acc (localChildren other)

hasLocalLabel :: PhpExpr -> Boolean
hasLocalLabel = case _ of
  PhpLabel _ -> true
  other -> any hasLocalLabel (localChildren other)

hasGotoTo :: Set String -> Array PhpExpr -> Boolean
hasGotoTo targets = any go
  where
  go = case _ of
    PhpGoto l -> Set.member l targets
    other -> any go (localChildren other)

containsGoto :: String -> PhpExpr -> Boolean
containsGoto lbl = go
  where
  go = case _ of
    PhpGoto l -> l == lbl
    other -> any go (localChildren other)

-- | True when a statement block has no internal labels, never jumps back into
-- | the loop (no back-edge `goto`, internal `goto`, or `continue`), and
-- | unconditionally exits the loop (`return`, `throw`, or outer `goto`).
isExitOnlyBlock :: String -> Set String -> Array PhpExpr -> Boolean
isExitOnlyBlock loopLabel internalLabels stmts =
  not (A.null stmts)
    && not (any hasLocalLabel stmts)
    && not (any (stmtStaysInLoop loopLabel internalLabels) stmts)
    && case A.last stmts of
      Just lastStmt -> stmtExits loopLabel internalLabels lastStmt
      Nothing -> false

stmtStaysInLoop :: String -> Set String -> PhpExpr -> Boolean
stmtStaysInLoop loopLabel internalLabels = go
  where
  go = case _ of
    PhpContinue -> true
    PhpGoto l -> l == loopLabel || Set.member l internalLabels
    other -> any go (localChildren other)

stmtExits :: String -> Set String -> PhpExpr -> Boolean
stmtExits loopLabel internalLabels = case _ of
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpGoto l -> l /= loopLabel && not (Set.member l internalLabels)
  PhpIf _ t e ->
    isExitOnlyBlock loopLabel internalLabels t && isExitOnlyBlock loopLabel internalLabels e
  _ -> false

-- | True when every non-exit statement in the loop contains no closures, no
-- | try/catch blocks, and no calls outside pure read-only PHP builtins.
isHoistSafeLoop :: String -> Set String -> Array PhpExpr -> Boolean
isHoistSafeLoop loopLabel internalLabels = allSafe
  where
  allSafe xs = not (any (not <<< go) xs)
  go = case _ of
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    PhpCompactLoop _ _ _ _ -> false
    PhpTryCatch _ _ _ -> false
    PhpCall _ _ -> false
    PhpDirectCall _ _ -> false
    PhpNamedCall name args -> isSafePurePhpBuiltin name && allSafe args
    PhpIf cond t e ->
      go cond
        && (isExitOnlyBlock loopLabel internalLabels t || allSafe t)
        && (isExitOnlyBlock loopLabel internalLabels e || allSafe e)
    other -> allSafe (localChildren other)

type ScanState =
  { assigned :: Set String
  , rawStrings :: Array String
  , stRead :: Set String
  , stWrite :: Set String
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
  , stCount: Set.empty
  , stBad: Set.empty
  , stUnguardedWrite: Set.empty
  , plainCount: Set.empty
  , plainUnguardedWrite: Set.empty
  }

-- | Analyze a hoist-safe loop body for loop-invariant `STArray` handles and
-- | constant-length plain arrays.
analyzeLoopArrays :: Set String -> String -> Set String -> Array PhpExpr -> HoistPlan
analyzeLoopArrays existingVars loopLabel internalLabels stmts =
  let
    ctx = { loopLabel, internalLabels, stGuards: [], plainGuards: [] }
    st = scanBlock ctx emptyScan stmts
    stCandidates = Set.toUnfoldable (Set.union st.stRead st.stWrite) :: Array String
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
    canHoistLen = Set.member v st.stCount
      && not (Set.member v st.stUnguardedWrite)
      && not (Set.member lenName existingVars)
  in
    if
      Set.member v st.assigned || Set.member v st.stBad || rawHit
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

allMentionedVars :: Array PhpExpr -> Set String
allMentionedVars = foldl go Set.empty
  where
  go acc = case _ of
    PhpVar v -> Set.insert v acc
    PhpAssign v rhs -> go (Set.insert v acc) rhs
    PhpUnset v -> Set.insert v acc
    PhpFunction caps args _ body ->
      foldl go (foldl (\s a -> Set.insert a.name s) (foldl (flip Set.insert) acc caps) args) body
    PhpCompactFunction caps args _ body ->
      foldl go (foldl (\s a -> Set.insert a.name s) (foldl (flip Set.insert) acc caps) args) body
    other -> foldl go acc (localChildren other)
