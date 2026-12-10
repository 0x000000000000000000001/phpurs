-- | ADT dispatch optimizations for `Phpurs.PhpPass.BranchClean`:
-- | 1. Multi-constructor `switch ($v::class)` dispatch for >= 4 consecutive
-- |    mutually-exclusive `instanceof` arms (O(1) Zend string hash jump table,
-- |    guarded by `\is_object($v)` so non-objects still reach pattern-match fail).
-- | 2. Hot-arm reordering for mutually-exclusive closed-ADT `instanceof` chains
-- |    (TCO back-edge > recursive/field-reading > leaf).
-- | 3. 3-way total-order trichotomy folding (`< / === / >` with two equal arms).
module Phpurs.PhpPass.BranchClean.AdtDispatch
  ( foldTrichotomy
  , lowerAdtSwitches
  , reorderHotTagChains
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (blockTerminates, isTcoLoopLabel)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks)
import Phpurs.PhpPass.BranchClean.Cse (isPureScrutinee)
import Phpurs.PhpPass.BranchClean.TcoTemps (ClosedAdtMap)

-- | Priority score for mutually-exclusive closed-ADT `instanceof` arm ordering:
-- | 2 = contains a TCO back-edge; 1 = contains a direct call or reads a
-- | constructor field on `scrut` (e.g. `Node`/`Cons`/`Just`); 0 = leaf/nullary.
armHotScore :: PhpExpr -> PhpExpr -> Int
armHotScore scrut arm =
  if hasTcoBackEdge arm then 2
  else if hasCallOrFieldRead scrut arm then 1
  else 0

hasTcoBackEdge :: PhpExpr -> Boolean
hasTcoBackEdge = go
  where
  go = case _ of
    PhpGoto l -> isTcoLoopLabel l
    other -> any go (localChildren other)

hasCallOrFieldRead :: PhpExpr -> PhpExpr -> Boolean
hasCallOrFieldRead scrut = go
  where
  go = case _ of
    PhpDirectCall _ _ -> true
    PhpPropertyAccess e _ | e == scrut -> true
    other -> any go (localChildren other)

-- | Reorder mutually-exclusive closed-ADT `instanceof` chains so TCO back-edge
-- | arms execute before loop-exiting base cases, preserving exact failure
-- | semantics on every possible PHP value.
reorderHotTagChains :: ClosedAdtMap -> Array PhpExpr -> Array PhpExpr
reorderHotTagChains closedAdts stmts0 =
  go [] (map (mapBlocks (reorderHotTagChains closedAdts)) stmts0)
  where
  go acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case matchTagChain closedAdts remaining of
      Just { scrut, arms, rest } ->
        let
          tier2 = A.filter (\a -> armHotScore scrut a == 2) arms
          tier1 = A.filter (\a -> armHotScore scrut a == 1) arms
          tier0 = A.filter (\a -> armHotScore scrut a == 0) arms
          reordered = tier2 <> tier1 <> tier0
        in
          go (acc <> reordered) rest
      Nothing -> go (A.snoc acc head) tail

matchTagChain
  :: ClosedAdtMap
  -> Array PhpExpr
  -> Maybe { scrut :: PhpExpr, arms :: Array PhpExpr, rest :: Array PhpExpr }
matchTagChain closedAdts stmts = case A.head stmts of
  Just (PhpIf (PhpInstanceOf scrut firstCls) firstBody [])
    | isPureScrutinee scrut && blockTerminates firstBody -> do
        family <- Map.lookup firstCls closedAdts
        let res = collectTagChain scrut family [] Set.empty stmts
        if A.length res.arms >= 2 then Just { scrut, arms: res.arms, rest: res.rest } else Nothing
  _ -> Nothing

collectTagChain
  :: PhpExpr
  -> Set String
  -> Array PhpExpr
  -> Set String
  -> Array PhpExpr
  -> { arms :: Array PhpExpr, rest :: Array PhpExpr }
collectTagChain scrut family acc seen remaining = case A.uncons remaining of
  Just { head: stmt@(PhpIf (PhpInstanceOf s cls) body []), tail }
    | s == scrut && Set.member cls family && not (Set.member cls seen) && blockTerminates body ->
        collectTagChain scrut family (A.snoc acc stmt) (Set.insert cls seen) tail
  _ -> { arms: acc, rest: remaining }

-- | Lower runs of >= `Budget.adtSwitchMinArms` consecutive terminating
-- | `if ($v instanceof \Cls) { ... }` arms into an O(1) `switch ($v::class)`
-- | guarded by `\is_object($v)`.
lowerAdtSwitches :: Array PhpExpr -> Array PhpExpr
lowerAdtSwitches = go []
  where
  go acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case matchAdtSwitch remaining of
      Just { stmt, rest } -> go (A.snoc acc stmt) rest
      Nothing -> go (A.snoc acc (mapBlocks lowerAdtSwitches head)) tail

matchAdtSwitch :: Array PhpExpr -> Maybe { stmt :: PhpExpr, rest :: Array PhpExpr }
matchAdtSwitch stmts = case A.head stmts of
  Just (PhpIf (PhpInstanceOf (PhpVar v) _) body []) | blockTerminates body ->
    let
      res = collectSwitchArms v [] Set.empty stmts
    in
      if A.length res.arms >= Budget.adtSwitchMinArms then
        let
          cases = map
            ( \a ->
                { matchCases: [ PhpRaw (a.cls <> "::class") ]
                , stmts: lowerAdtSwitches a.body
                }
            )
            res.arms
          sw = PhpSwitch (PhpRaw ("$" <> safeName v <> "::class")) cases Nothing
          guarded = PhpIf (PhpNamedCall "\\is_object" [ PhpVar v ]) [ sw ] []
        in
          Just { stmt: guarded, rest: res.rest }
      else Nothing
  _ -> Nothing

type SwitchArm = { cls :: String, body :: Array PhpExpr }

collectSwitchArms
  :: String
  -> Array SwitchArm
  -> Set String
  -> Array PhpExpr
  -> { arms :: Array SwitchArm, rest :: Array PhpExpr }
collectSwitchArms v acc seen remaining = case A.uncons remaining of
  Just { head: PhpIf (PhpInstanceOf (PhpVar v2) cls) body [], tail }
    | v2 == v
    , not (Set.member cls seen)
    , blockTerminates body
    , not (any hasBareContinue body) ->
        collectSwitchArms v (A.snoc acc { cls, body }) (Set.insert cls seen) tail
  _ -> { arms: acc, rest: remaining }

hasBareContinue :: PhpExpr -> Boolean
hasBareContinue = case _ of
  PhpContinue -> true
  PhpWhile _ _ -> false
  PhpSwitch _ _ _ -> false
  other -> any hasBareContinue (localChildren other)

-- | Fold 3-way total-order trichotomy (`< / === / >`) on an integer or string
-- | comparison where two arms assign the same expression to a branch slot `$__tN`
-- | (e.g. `max 0 x` / `min` lowered via `Ord`), into a single ternary assignment.
foldTrichotomy :: Array PhpExpr -> Array PhpExpr
foldTrichotomy = go []
  where
  go acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case matchTrichotomy head tail of
      Just { stmt, rest } -> go (A.snoc acc stmt) rest
      Nothing -> go (A.snoc acc (mapBlocks foldTrichotomy head)) tail

matchTrichotomy :: PhpExpr -> Array PhpExpr -> Maybe { stmt :: PhpExpr, rest :: Array PhpExpr }
matchTrichotomy head tail = case head of
  PhpAssign t0 PhpNull -> do
    { head: s1, tail: r1 } <- A.uncons tail
    { head: s2, tail: r2 } <- A.uncons r1
    { head: s3, tail: r3 } <- A.uncons r2
    { head: s4, tail: r4 } <- A.uncons r3
    { head: s5, tail: rest } <- A.uncons r4
    case s1, s2, s3, s4, s5 of
      PhpIf (PhpBinOp op1 l1 r1e) [ PhpAssign t1 v1, PhpGoto e1 ] [],
      PhpIf (PhpBinOp op2 l2 r2e) [ PhpAssign t2 v2, PhpGoto e2 ] [],
      PhpIf (PhpBinOp op3 l3 r3e) [ PhpAssign t3 v3, PhpGoto e3 ] [],
      PhpThrow _,
      PhpLabel endLbl
        | t0 == t1 && t0 == t2 && t0 == t3 && e1 == endLbl && e2 == endLbl && e3 == endLbl
        , l1 == l2 && l1 == l3 && r1e == r2e && r1e == r3e
        , isTotalOrderPair l1 r1e
        , isTrichotomyOps op1 op2 op3 ->
            foldTriValues t0 l1 r1e op1 v1 op2 v2 op3 v3 rest
      _, _, _, _, _ -> Nothing
  _ -> Nothing

foldTriValues
  :: String
  -> PhpExpr
  -> PhpExpr
  -> String
  -> PhpExpr
  -> String
  -> PhpExpr
  -> String
  -> PhpExpr
  -> Array PhpExpr
  -> Maybe { stmt :: PhpExpr, rest :: Array PhpExpr }
foldTriValues tVar l r op1 v1 op2 v2 op3 v3 rest
  | v2 == v3 = Just { stmt: PhpAssign tVar (PhpTernary (PhpBinOp op1 l r) v1 v2), rest }
  | v1 == v3 = Just { stmt: PhpAssign tVar (PhpTernary (PhpBinOp op2 l r) v2 v1), rest }
  | v1 == v2 = Just { stmt: PhpAssign tVar (PhpTernary (PhpBinOp op3 l r) v3 v1), rest }
  | otherwise = Nothing

isTotalOrderPair :: PhpExpr -> PhpExpr -> Boolean
isTotalOrderPair l r = isIntOrStrLit l || isIntOrStrLit r
  where
  isIntOrStrLit = case _ of
    PhpInt _ -> true
    PhpString _ -> true
    _ -> false

isTrichotomyOps :: String -> String -> String -> Boolean
isTrichotomyOps a b c =
  let
    s = Set.fromFoldable [ a, b, c ]
  in
    Set.size s == 3 && Set.member "<" s && Set.member "===" s && Set.member ">" s
