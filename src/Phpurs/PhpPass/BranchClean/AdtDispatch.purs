-- | ADT dispatch optimizations for `Phpurs.PhpPass.BranchClean`:
-- | 1. Multi-constructor `switch ($v::class)` dispatch for >= 4 consecutive
-- |    mutually-exclusive `instanceof` arms (O(1) Zend string hash jump table,
-- |    guarded by `\is_object($v)` so non-objects still reach pattern-match fail).
-- | 2. Hot-arm priority scoring (TCO back-edge > recursive/field-reading > leaf).
-- | 3. 3-way total-order trichotomy folding (`< / === / >` with two equal arms).
module Phpurs.PhpPass.BranchClean.AdtDispatch
  ( armHotScore
  , foldTrichotomy
  , lowerAdtSwitches
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren)
import Phpurs.PhpPass.StArrayHoist.Analyze (isTcoLoopLabel)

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
      Nothing -> go (A.snoc acc (mapSubBlocks lowerAdtSwitches head)) tail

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
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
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
      Nothing -> go (A.snoc acc (mapSubBlocks foldTrichotomy head)) tail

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

stmtTerminates :: PhpExpr -> Boolean
stmtTerminates = case _ of
  PhpGoto _ -> true
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpIf _ t e -> blockTerminates t && blockTerminates e
  _ -> false

blockTerminates :: Array PhpExpr -> Boolean
blockTerminates stmts = case A.last stmts of
  Just s -> stmtTerminates s
  Nothing -> false

mapSubBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapSubBlocks f = case _ of
  PhpIf cond t e -> PhpIf cond (f t) (f e)
  PhpWhile cond body -> PhpWhile cond (f body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (f tryB) errVar (f catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = f c.stmts }) cases) (map f mbDef)
  other -> other
