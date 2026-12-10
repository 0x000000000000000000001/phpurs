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
import Data.Foldable (any, foldl)
import Data.List (List(..))
import Data.List as List
import Data.Map as Map
import Data.Maybe (Maybe(..), maybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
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
    PhpIf _ t e -> any go t || any go e
    PhpWhile _ body -> any go body
    PhpTryCatch tryB _ catchB -> any go tryB || any go catchB
    PhpSwitch _ cases mbDef ->
      any (\c -> any go c.stmts) cases || maybe false (any go) mbDef
    _ -> false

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
  A.fromFoldable (List.reverse (go Nil 0))
  where
  mapped = map (mapBlocks (reorderHotTagChains closedAdts)) stmts0
  len = A.length mapped
  go acc i
    | i >= len = acc
    | otherwise = case A.index mapped i of
        Nothing -> acc
        Just head -> case matchTagChainAt closedAdts mapped i of
          Just { scrut, arms, nextIdx } ->
            let
              scored = map (\a -> Tuple (armHotScore scrut a) a) arms
              pick s = A.mapMaybe (\(Tuple sc a) -> if sc == s then Just a else Nothing) scored
              acc2 = foldl (flip Cons) acc (pick 2)
              acc1 = foldl (flip Cons) acc2 (pick 1)
              acc0 = foldl (flip Cons) acc1 (pick 0)
            in
              go acc0 nextIdx
          Nothing -> go (Cons head acc) (i + 1)

matchTagChainAt
  :: ClosedAdtMap
  -> Array PhpExpr
  -> Int
  -> Maybe { scrut :: PhpExpr, arms :: Array PhpExpr, nextIdx :: Int }
matchTagChainAt closedAdts stmts start = case A.index stmts start of
  Just (PhpIf (PhpInstanceOf scrut firstCls) firstBody [])
    | isPureScrutinee scrut && blockTerminates firstBody -> do
        family <- Map.lookup firstCls closedAdts
        let res = collectTagChainAt scrut family Nil Set.empty stmts start
        if res.nextIdx - start >= 2 then
          Just { scrut, arms: A.fromFoldable (List.reverse res.rev), nextIdx: res.nextIdx }
        else Nothing
  _ -> Nothing

collectTagChainAt
  :: PhpExpr
  -> Set String
  -> List PhpExpr
  -> Set String
  -> Array PhpExpr
  -> Int
  -> { rev :: List PhpExpr, nextIdx :: Int }
collectTagChainAt scrut family rev seen stmts i = case A.index stmts i of
  Just stmt@(PhpIf (PhpInstanceOf s cls) body [])
    | s == scrut && Set.member cls family && not (Set.member cls seen) && blockTerminates body ->
        collectTagChainAt scrut family (Cons stmt rev) (Set.insert cls seen) stmts (i + 1)
  _ -> { rev, nextIdx: i }

-- | Lower runs of >= `Budget.adtSwitchMinArms` consecutive terminating
-- | `if ($v instanceof \Cls) { ... }` arms into an O(1) `switch ($v::class)`
-- | guarded by `\is_object($v)`.
lowerAdtSwitches :: Array PhpExpr -> Array PhpExpr
lowerAdtSwitches stmts = A.fromFoldable (List.reverse (go Nil 0))
  where
  len = A.length stmts
  go acc i
    | i >= len = acc
    | otherwise = case A.index stmts i of
        Nothing -> acc
        Just head -> case matchAdtSwitchAt stmts i of
          Just { stmt, nextIdx } -> go (Cons stmt acc) nextIdx
          Nothing -> go (Cons (mapBlocks lowerAdtSwitches head) acc) (i + 1)

matchAdtSwitchAt :: Array PhpExpr -> Int -> Maybe { stmt :: PhpExpr, nextIdx :: Int }
matchAdtSwitchAt stmts start = case A.index stmts start of
  Just (PhpIf (PhpInstanceOf (PhpVar v) _) body []) | blockTerminates body ->
    let
      res = collectSwitchArmsAt v Nil Set.empty stmts start
    in
      if res.nextIdx - start >= Budget.adtSwitchMinArms then
        let
          arms = A.fromFoldable (List.reverse res.rev)
          cases = map
            ( \a ->
                { matchCases: [ PhpRaw (a.cls <> "::class") ]
                , stmts: lowerAdtSwitches a.body
                }
            )
            arms
          sw = PhpSwitch (PhpRaw ("$" <> safeName v <> "::class")) cases Nothing
          guarded = PhpIf (PhpNamedCall "\\is_object" [ PhpVar v ]) [ sw ] []
        in
          Just { stmt: guarded, nextIdx: res.nextIdx }
      else Nothing
  _ -> Nothing

type SwitchArm = { cls :: String, body :: Array PhpExpr }

collectSwitchArmsAt
  :: String
  -> List SwitchArm
  -> Set String
  -> Array PhpExpr
  -> Int
  -> { rev :: List SwitchArm, nextIdx :: Int }
collectSwitchArmsAt v rev seen stmts i = case A.index stmts i of
  Just (PhpIf (PhpInstanceOf (PhpVar v2) cls) body [])
    | v2 == v
    , not (Set.member cls seen)
    , blockTerminates body
    , not (any hasBareContinue body) ->
        collectSwitchArmsAt v (Cons { cls, body } rev) (Set.insert cls seen) stmts (i + 1)
  _ -> { rev, nextIdx: i }

hasBareContinue :: PhpExpr -> Boolean
hasBareContinue = case _ of
  PhpContinue -> true
  PhpWhile _ _ -> false
  PhpSwitch _ _ _ -> false
  PhpIf _ t e -> any hasBareContinue t || any hasBareContinue e
  PhpTryCatch tryB _ catchB -> any hasBareContinue tryB || any hasBareContinue catchB
  _ -> false

-- | Fold 3-way total-order trichotomy (`< / === / >`) on an integer or string
-- | comparison where two arms assign the same expression to a branch slot `$__tN`
-- | (e.g. `max 0 x` / `min` lowered via `Ord`), into a single ternary assignment.
foldTrichotomy :: Array PhpExpr -> Array PhpExpr
foldTrichotomy stmts = A.fromFoldable (List.reverse (go Nil 0))
  where
  len = A.length stmts
  go acc i
    | i >= len = acc
    | otherwise = case A.index stmts i of
        Nothing -> acc
        Just head -> case matchTrichotomyAt head stmts (i + 1) of
          Just { stmt, nextIdx } -> go (Cons stmt acc) nextIdx
          Nothing -> go (Cons (mapBlocks foldTrichotomy head) acc) (i + 1)

matchTrichotomyAt :: PhpExpr -> Array PhpExpr -> Int -> Maybe { stmt :: PhpExpr, nextIdx :: Int }
matchTrichotomyAt head stmts i = case head of
  PhpAssign t0 PhpNull -> do
    s1 <- A.index stmts i
    s2 <- A.index stmts (i + 1)
    s3 <- A.index stmts (i + 2)
    s4 <- A.index stmts (i + 3)
    s5 <- A.index stmts (i + 4)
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
            foldTriValues t0 l1 r1e op1 v1 op2 v2 op3 v3 (i + 5)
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
  -> Int
  -> Maybe { stmt :: PhpExpr, nextIdx :: Int }
foldTriValues tVar l r op1 v1 op2 v2 op3 v3 nextIdx
  | v2 == v3 = Just { stmt: PhpAssign tVar (PhpTernary (PhpBinOp op1 l r) v1 v2), nextIdx }
  | v1 == v3 = Just { stmt: PhpAssign tVar (PhpTernary (PhpBinOp op2 l r) v2 v1), nextIdx }
  | v1 == v2 = Just { stmt: PhpAssign tVar (PhpTernary (PhpBinOp op3 l r) v3 v1), nextIdx }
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
