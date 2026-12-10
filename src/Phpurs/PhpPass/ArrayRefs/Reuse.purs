-- | General linear owned-node reuse for multi-node and single-node tree
-- | restructurings. Parses allocation trees, builds a proven-dead owned pool,
-- | and greedily matches allocations to dead nodes before delegating emission.
module Phpurs.PhpPass.ArrayRefs.Reuse
  ( module ReuseEmitReexport
  , tryReuseTree
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpPass.ArrayRefs.ReuseEmit (Assigns) as ReuseEmitReexport
import Phpurs.PhpPass.ArrayRefs.ReuseEmit
  ( AllocInfo
  , AllocTree(..)
  , Assigns
  , emitReuseStmts
  , isUnchangedField
  )
import Phpurs.PhpPass.ArrayRefs.Support (callHead, exprChildren)

parseAllocTree :: String -> PhpExpr -> Maybe { tree :: AllocTree, nodes :: Array AllocInfo }
parseAllocTree cls root = case parseNode cls 0 root of
  Just r | not (Array.null r.nodes) -> Just { tree: r.tree, nodes: r.nodes }
  _ -> Nothing

parseNode
  :: String
  -> Int
  -> PhpExpr
  -> Maybe { tree :: AllocTree, nodes :: Array AllocInfo, next :: Int }
parseNode cls nextId = case _ of
  PhpNew c args
    | c == cls -> do
        children <- parseArgs cls nextId args
        let myId = children.next
        let myTree = AllocNode myId children.trees
        let myInfo = { id: myId, args: children.trees }
        Just { tree: myTree, nodes: Array.snoc children.nodes myInfo, next: myId + 1 }
    | otherwise -> Nothing
  other ->
    if containsAnyNew other then Nothing
    else Just { tree: AllocLeaf other, nodes: [], next: nextId }

parseArgs
  :: String
  -> Int
  -> Array PhpExpr
  -> Maybe { trees :: Array AllocTree, nodes :: Array AllocInfo, next :: Int }
parseArgs cls nid = foldl step (Just { trees: [], nodes: [], next: nid })
  where
  step accM el = do
    acc <- accM
    r <- parseNode cls acc.next el
    pure { trees: Array.snoc acc.trees r.tree, nodes: acc.nodes <> r.nodes, next: r.next }

containsAnyNew :: PhpExpr -> Boolean
containsAnyNew = case _ of
  PhpNew _ _ -> true
  e -> any containsAnyNew (exprChildren e)

collectLeaves :: AllocTree -> Array PhpExpr
collectLeaves = case _ of
  AllocLeaf e -> [ e ]
  AllocNode _ args -> Array.concatMap collectLeaves args

-- | Collect all expressions `base` whose `->valueK` field is read inside `e`.
collectFieldBases :: PhpExpr -> Array PhpExpr
collectFieldBases = go
  where
  go = case _ of
    PhpPropertyAccess base _ -> Array.cons base (go base)
    e -> Array.concatMap go (exprChildren e)

tryReuseTree
  :: Map String (Set Int)
  -> Assigns
  -> Array PhpExpr
  -> Array String
  -> String
  -> PhpExpr
  -> Maybe { stmts :: Array PhpExpr, result :: PhpExpr }
tryReuseTree byRef assigns nonNull promoted cls expr = do
  parsed <- parseAllocTree cls expr
  let leaves = collectLeaves parsed.tree
  let deadPool = collectDeadPool byRef assigns nonNull promoted leaves
  if Array.null deadPool then Nothing
  else
    let
      matched = greedyMatch assigns parsed.nodes deadPool
    in
      if Map.isEmpty matched then Nothing
      else Just (emitReuseStmts cls assigns parsed.tree parsed.nodes matched)

-- | Gather proven uniquely-owned, proven non-null `cls` nodes in scope and keep
-- | only strictly dead nodes (never returned whole or inside a returned ancestor).
collectDeadPool
  :: Map String (Set Int)
  -> Assigns
  -> Array PhpExpr
  -> Array String
  -> Array PhpExpr
  -> Array PhpExpr
collectDeadPool byRef assigns nonNull promoted leaves =
  let
    readBases = Array.nubEq (Array.concatMap collectFieldBases leaves)
    ownedParams = collectOwnedParams assigns nonNull promoted leaves
    ownedLocals = collectOwnedLocals byRef assigns nonNull promoted readBases
    baseRoots = Array.nubEq (ownedParams <> ownedLocals)
    ownedChildren = collectOwnedChildren assigns nonNull readBases ownedLocals baseRoots
    pool = Array.nubEq (baseRoots <> ownedChildren)
  in
    Array.filter (\node -> not (isAliveInLeaves assigns leaves node)) pool

-- | Promoted parameters proven non-null (via `!== null` or field reads).
collectOwnedParams :: Assigns -> Array PhpExpr -> Array String -> Array PhpExpr -> Array PhpExpr
collectOwnedParams assigns nonNull promoted leaves = Array.mapMaybe check promoted
  where
  check p =
    let
      vp = PhpVar p
    in
      if Array.elem vp nonNull || hasLocalFieldRead assigns p leaves then Just vp else Nothing

-- | Locals bound to a promoted-call result or a child field of a promoted param,
-- | proven non-null and of class `cls`.
collectOwnedLocals
  :: Map String (Set Int)
  -> Assigns
  -> Array PhpExpr
  -> Array String
  -> Array PhpExpr
  -> Array PhpExpr
collectOwnedLocals byRef assigns nonNull promoted readBases =
  Array.mapMaybe check (Map.toUnfoldable assigns :: Array (Tuple String (Maybe PhpExpr)))
  where
  check (Tuple name (Just rhs)) =
    let
      vn = PhpVar name
      isOwnedCall = isOwnedCallResult byRef promoted rhs
      isOwnedChildField = case rhs of
        PhpPropertyAccess (PhpVar p) _ -> Array.elem p promoted
        _ -> false
    in
      if isOwnedCall && Array.elem vn nonNull then Just vn
      else if isOwnedChildField && Array.elem vn nonNull && Array.elem vn readBases then Just vn
      else Nothing
  check _ = Nothing

-- | Depth-1 child paths `base->valueK` from owned roots that are proven non-null,
-- | have a field read in `leaves`, and are not already aliased by `ownedLocals`.
collectOwnedChildren
  :: Assigns
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
collectOwnedChildren assigns nonNull readBases ownedLocals baseRoots =
  Array.filter isEligible readBases
  where
  aliasedChildExprs = Array.mapMaybe lookupRhs ownedLocals
  lookupRhs = case _ of
    PhpVar name -> case Map.lookup name assigns of
      Just (Just rhs) -> Just rhs
      _ -> Nothing
    _ -> Nothing
  isEligible = case _ of
    cand@(PhpPropertyAccess base _) ->
      Array.elem base baseRoots
        && Array.elem cand nonNull
        && not (Array.elem cand aliasedChildExprs)
    _ -> false

-- | True when `rhs` is a direct or curried call passing a promoted parameter
-- | (or its child field) into a promoted reference parameter slot.
isOwnedCallResult :: Map String (Set Int) -> Array String -> PhpExpr -> Boolean
isOwnedCallResult byRef promoted rhs = case callHead rhs of
  Just { target, args } -> case Map.lookup target byRef of
    Just paramIdxs -> any
      ( \ix -> case Array.index args ix of
          Just (PhpVar p) -> Array.elem p promoted
          Just (PhpPropertyAccess (PhpVar p) _) -> Array.elem p promoted
          _ -> false
      )
      (Set.toUnfoldable paramIdxs :: Array Int)
    Nothing -> false
  Nothing -> false

hasLocalFieldRead :: Assigns -> String -> Array PhpExpr -> Boolean
hasLocalFieldRead assigns p leaves = any check leaves
  where
  check = case _ of
    PhpVar v -> case Map.lookup v assigns of
      Just (Just (PhpPropertyAccess (PhpVar q) _)) -> q == p
      _ -> false
    PhpPropertyAccess (PhpVar q) _ | q == p -> true
    e -> any check (exprChildren e)

-- | A node in `pool` is alive if any leaf returns `node` itself OR returns an
-- | ancestor of `node` (which still points to `node`).
isAliveInLeaves :: Assigns -> Array PhpExpr -> PhpExpr -> Boolean
isAliveInLeaves assigns leaves node =
  any (\leaf -> leaf == node || isAncestorOf assigns leaf node) leaves

isAncestorOf :: Assigns -> PhpExpr -> PhpExpr -> Boolean
isAncestorOf assigns anc desc = case desc of
  PhpPropertyAccess inner _ -> inner == anc || isAncestorOf assigns anc inner
  PhpVar v -> case Map.lookup v assigns of
    Just (Just (PhpPropertyAccess inner _)) -> inner == anc || isAncestorOf assigns anc inner
    _ -> false
  _ -> false

-- | Greedily assign each `AllocInfo` the dead node maximizing matching unchanged fields.
greedyMatch :: Assigns -> Array AllocInfo -> Array PhpExpr -> Map Int PhpExpr
greedyMatch assigns nodes deadPool =
  let
    pairs = Array.concatMap (\info -> Array.mapWithIndex (scoreCandidate assigns info) deadPool)
      nodes
    sorted = Array.sortBy (\a b -> compare b.score a.score) pairs
    step acc cand =
      if Map.member cand.allocId acc.assigned || Set.member cand.pIdx acc.usedPool then acc
      else
        { assigned: Map.insert cand.allocId cand.node acc.assigned
        , usedPool: Set.insert cand.pIdx acc.usedPool
        }
  in
    (foldl step { assigned: Map.empty, usedPool: Set.empty } sorted).assigned

scoreCandidate
  :: Assigns
  -> AllocInfo
  -> Int
  -> PhpExpr
  -> { allocId :: Int, pIdx :: Int, node :: PhpExpr, score :: Int }
scoreCandidate assigns info pIdx node =
  let
    score = Array.length
      ( Array.mapMaybe identity
          ( Array.mapWithIndex
              ( \j child -> case child of
                  AllocLeaf leafExpr | isUnchangedField assigns node j leafExpr -> Just unit
                  _ -> Nothing
              )
              info.args
          )
      )
  in
    { allocId: info.id, pIdx, node, score }
