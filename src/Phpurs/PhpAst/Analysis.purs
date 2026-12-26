-- | Shared CFG, liveness, variable-mention, purity, and TCO-loop analyses over
-- | `Phpurs.PhpAst`. Centralizes structural helpers used across PHP passes so
-- | passes do not duplicate AST walks or cross-import sibling pass internals.
module Phpurs.PhpAst.Analysis
  ( SingleEntryLoop
  , allMentionedVars
  , astNodeCount
  , blockTerminates
  , collectAssigned
  , collectLabels
  , containsGoto
  , flattenCalls
  , freshLocalName
  , hasGotoTo
  , hasLocalLabel
  , hasTryCatch
  , isAssignedIn
  , isExitOnlyBlock
  , isHoistSafeLoop
  , isSafePurePhpBuiltin
  , isTcoLoopLabel
  , localNodes
  , matchModuleCall
  , mentionsVar
  , safePurePhpBuiltins
  , sliceSingleEntryTcoLoop
  , stmtTerminates
  , stripRef
  , substLocalVar
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Maybe (Maybe(..), fromMaybe, maybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (anyLocalChild, foldlLocalChildren, localChildren, mapChildren)

-- | Strip a leading `&` from a PHP by-reference capture or parameter name.
stripRef :: String -> String
stripRef name = fromMaybe name (String.stripPrefix (Pattern "&") name)

-- | True when a PHP label names a compiler-generated TCO loop header.
isTcoLoopLabel :: String -> Boolean
isTcoLoopLabel lbl =
  String.contains (Pattern "tco_loop_") lbl
    || String.contains (Pattern "tco_eff_loop_") lbl

-- | Pure, read-only PHP built-in functions safe to hoist or evaluate inside
-- | alias-sensitive loops (no heap mutation, no callback invocation, no I/O).
safePurePhpBuiltins :: Set String
safePurePhpBuiltins = Set.fromFoldable
  [ "\\count"
  , "count"
  , "\\intdiv"
  , "\\phpurs_int_div"
  , "\\phpurs_int_mod"
  , "\\abs"
  , "\\min"
  , "\\max"
  , "\\floor"
  , "\\ceil"
  , "\\round"
  , "\\sqrt"
  , "\\strlen"
  , "\\strcmp"
  , "\\fdiv"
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
  , "\\is_object"
  , "\\is_array"
  , "\\is_int"
  , "\\is_float"
  , "\\is_string"
  , "\\is_bool"
  , "\\is_null"
  , "\\is_scalar"
  , "\\is_finite"
  , "\\is_nan"
  ]

isSafePurePhpBuiltin :: String -> Boolean
isSafePurePhpBuiltin name = Set.member name safePurePhpBuiltins

collectLabels :: Array PhpExpr -> Set String
collectLabels = foldl go Set.empty
  where
  go acc = case _ of
    PhpLabel l -> Set.insert l acc
    PhpIf _ t e -> foldl go (foldl go acc t) e
    PhpWhile _ body -> foldl go acc body
    PhpTryCatch tryB _ catchB -> foldl go (foldl go acc tryB) catchB
    PhpSwitch _ cases mbDef ->
      let
        acc1 = foldl (\a c -> foldl go a c.stmts) acc cases
      in
        maybe acc1 (foldl go acc1) mbDef
    _ -> acc

hasLocalLabel :: PhpExpr -> Boolean
hasLocalLabel = case _ of
  PhpLabel _ -> true
  PhpIf _ t e -> any hasLocalLabel t || any hasLocalLabel e
  PhpWhile _ body -> any hasLocalLabel body
  PhpTryCatch tryB _ catchB -> any hasLocalLabel tryB || any hasLocalLabel catchB
  PhpSwitch _ cases mbDef ->
    any (\c -> any hasLocalLabel c.stmts) cases || maybe false (any hasLocalLabel) mbDef
  _ -> false

hasGotoTo :: Set String -> Array PhpExpr -> Boolean
hasGotoTo targets = any go
  where
  go = case _ of
    PhpGoto l -> Set.member l targets
    PhpIf _ t e -> any go t || any go e
    PhpWhile _ body -> any go body
    PhpTryCatch tryB _ catchB -> any go tryB || any go catchB
    PhpSwitch _ cases mbDef ->
      any (\c -> any go c.stmts) cases || maybe false (any go) mbDef
    _ -> false

containsGoto :: String -> PhpExpr -> Boolean
containsGoto lbl = go
  where
  go = case _ of
    PhpGoto l -> l == lbl
    PhpIf _ t e -> any go t || any go e
    PhpWhile _ body -> any go body
    PhpTryCatch tryB _ catchB -> any go tryB || any go catchB
    PhpSwitch _ cases mbDef ->
      any (\c -> any go c.stmts) cases || maybe false (any go) mbDef
    _ -> false

-- | True when a single statement unconditionally transfers control out of the
-- | enclosing sequential block (`return`, `throw`, `goto`, `continue`, or an
-- | exhaustive `if`/`else` whose arms both terminate).
stmtTerminates :: PhpExpr -> Boolean
stmtTerminates = case _ of
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpGoto _ -> true
  PhpContinue -> true
  PhpIf _ t e -> not (A.null t) && not (A.null e) && blockTerminates t && blockTerminates e
  _ -> false

blockTerminates :: Array PhpExpr -> Boolean
blockTerminates stmts = case A.last stmts of
  Just lastStmt -> stmtTerminates lastStmt
  Nothing -> false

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
    PhpSwitch subj cases mbDef ->
      go subj
        && all
          ( \c -> allSafe c.matchCases &&
              (isExitOnlyBlock loopLabel internalLabels c.stmts || allSafe c.stmts)
          )
          cases
        && maybe true (\d -> isExitOnlyBlock loopLabel internalLabels d || allSafe d) mbDef
    other -> allSafe (localChildren other)

-- | Slice of a statement list around a single-entry TCO loop starting at `idx`.
type SingleEntryLoop =
  { label :: String
  , prefix :: Array PhpExpr
  , body :: Array PhpExpr
  , suffix :: Array PhpExpr
  , internalLabels :: Set String
  }

-- | Attempt to partition `stmts` around a TCO loop label at `idx` when no
-- | statement outside the loop jumps into the loop body or its internal labels.
sliceSingleEntryTcoLoop :: Int -> Array PhpExpr -> Maybe SingleEntryLoop
sliceSingleEntryTcoLoop idx stmts = case A.index stmts idx of
  Just (PhpLabel lbl) | isTcoLoopLabel lbl -> do
    let afterLabel = A.drop (idx + 1) stmts
    lastBackRel <- A.findLastIndex (containsGoto lbl) afterLabel
    let
      prefix = A.take idx stmts
      body = A.take (lastBackRel + 1) afterLabel
      suffix = A.drop (lastBackRel + 1) afterLabel
      internalLabels = collectLabels body
      protected = Set.insert lbl internalLabels
    if hasGotoTo protected prefix || hasGotoTo protected suffix then Nothing
    else Just { label: lbl, prefix, body, suffix, internalLabels }
  _ -> Nothing

-- | True when `v` is referenced (read, written, captured, unset, or spliced in
-- | `PhpRaw`) anywhere inside the current local function scope.
mentionsVar :: String -> PhpExpr -> Boolean
mentionsVar v = go
  where
  dollarNeedle = Pattern ("$" <> safeName v)
  go = case _ of
    PhpVar name -> name == v
    PhpAssign name rhs -> name == v || go rhs
    PhpUnset name -> name == v
    PhpRaw raw -> String.contains dollarNeedle raw
    PhpFunction caps _ _ _ -> A.any (\c -> stripRef c == v) caps
    PhpCompactFunction caps _ _ _ -> A.any (\c -> stripRef c == v) caps
    PhpTryCatch tryB errVar catchB -> errVar == v || any go tryB || any go catchB
    other -> anyLocalChild go other

-- | True when `v` is assigned, unset, caught, or captured by reference in the
-- | current local scope.
isAssignedIn :: String -> PhpExpr -> Boolean
isAssignedIn v = go
  where
  go = case _ of
    PhpAssign name rhs -> name == v || go rhs
    PhpAssignExpr (PhpVar name) rhs -> name == v || go rhs
    PhpUnset name -> name == v
    PhpFunction caps _ _ _ -> A.elem ("&" <> v) caps
    PhpCompactFunction caps _ _ _ -> A.elem ("&" <> v) caps
    PhpTryCatch tryB errVar catchB -> errVar == v || any go tryB || any go catchB
    other -> anyLocalChild go other

-- | Collect every local variable assigned, unset, caught, or captured by
-- | reference in the current local scope.
collectAssigned :: Array PhpExpr -> Set String
collectAssigned = foldl go Set.empty
  where
  go acc = case _ of
    PhpAssign name rhs -> go (Set.insert name acc) rhs
    PhpAssignExpr (PhpVar name) rhs -> go (Set.insert name acc) rhs
    PhpUnset name -> Set.insert name acc
    PhpFunction caps _ _ _ -> foldl addByRef acc caps
    PhpCompactFunction caps _ _ _ -> foldl addByRef acc caps
    PhpTryCatch tryB errVar catchB -> foldl go (foldl go (Set.insert errVar acc) tryB) catchB
    other -> foldlLocalChildren go acc other
  addByRef acc cap = case String.stripPrefix (Pattern "&") cap of
    Just name -> Set.insert name acc
    Nothing -> acc

-- | Collect all local variable names mentioned in the current function scope
-- | (stripping `&` on by-reference closure captures).
allMentionedVars :: Array PhpExpr -> Set String
allMentionedVars = foldl go Set.empty
  where
  go acc = case _ of
    PhpVar name -> Set.insert name acc
    PhpAssign name rhs -> go (Set.insert name acc) rhs
    PhpUnset name -> Set.insert name acc
    PhpFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    PhpCompactFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    PhpTryCatch tryB errVar catchB -> foldl go (foldl go (Set.insert errVar acc) tryB) catchB
    other -> foldlLocalChildren go acc other

hasTryCatch :: Array PhpExpr -> Boolean
hasTryCatch = any go
  where
  go = case _ of
    PhpTryCatch _ _ _ -> true
    other -> anyLocalChild go other

-- | Total number of AST nodes in the current local scope (nested closures count
-- | as 1 leaf node).
astNodeCount :: Array PhpExpr -> Int
astNodeCount = foldl (\acc e -> acc + countOne e) 0
  where
  countOne e = 1 + foldlLocalChildren (\a c -> a + countOne c) 0 e

-- | Flatten all AST nodes in the current local scope (pre-order).
localNodes :: PhpExpr -> Array PhpExpr
localNodes e = [ e ] <> A.concatMap localNodes (localChildren e)

-- | Replace every local read of `oldVar` with `replacement` without entering
-- | nested closures. Does not rewrite assignment targets.
substLocalVar :: String -> PhpExpr -> PhpExpr -> PhpExpr
substLocalVar oldVar replacement = go
  where
  go = case _ of
    PhpVar name | name == oldVar -> replacement
    fn@(PhpFunction _ _ _ _) -> fn
    fn@(PhpCompactFunction _ _ _ _) -> fn
    other -> mapChildren go other

-- | Flatten nested non-empty `PhpCall` applications into `(callee, allArgs)`.
-- | Stops at zero-argument calls (`[]`, such as IIFEs and Effect thunks) so
-- | their invocation boundary is never erased.
flattenCalls :: PhpExpr -> Tuple PhpExpr (Array PhpExpr)
flattenCalls = case _ of
  PhpCall inner args | not (A.null args) ->
    let
      Tuple root prevArgs = flattenCalls inner
    in
      Tuple root (prevArgs <> args)
  other -> Tuple other []

-- | Match a direct or global call targeting an identifier in the current module.
matchModuleCall :: Array String -> String -> PhpExpr -> Maybe (Tuple String (Array PhpExpr))
matchModuleCall ns modPrefix expr = case expr of
  PhpDirectCall name args ->
    Just (Tuple (fromMaybe name (String.stripPrefix (Pattern modPrefix) name)) args)
  PhpCall _ _ -> case flattenCalls expr of
    Tuple (PhpGlobalVar (Just callNs) ident) args | callNs == ns -> Just (Tuple ident args)
    Tuple (PhpGlobalVar Nothing name) args ->
      Just (Tuple (fromMaybe name (String.stripPrefix (Pattern modPrefix) name)) args)
    _ -> Nothing
  _ -> Nothing

-- | Allocate a fresh local variable name `prefix <> show n` not in `used`.
freshLocalName :: Set String -> String -> String
freshLocalName used prefix = go 0
  where
  go n =
    let
      cand = prefix <> show n
    in
      if Set.member cand used then go (n + 1) else cand
