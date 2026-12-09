-- | Rewrite owned-node rebuilds (both single-node slot updates and multi-node
-- | linear tree restructurings such as rotations) into staged in-place field
-- | writes. Relies on `ArrayRefs`'s sound uniqueness & no-DAG proofs.
module Phpurs.PhpPass.ArrayRefs.Rebuild
  ( mutateRebuilds
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpPass.ArrayRefs.Support (callHead, exprChildren, fieldAccessor)
import Phpurs.PhpAst (PhpExpr(..))

-- | Unique local assignments of a body; an ambiguous local maps to Nothing.
type Assigns = Map String (Maybe PhpExpr)

collectAssigns :: Array PhpExpr -> Assigns
collectAssigns statements = Array.foldl collect Map.empty (allStatements statements)
  where
  allStatements ss = Array.concatMap statementAndChildren ss
  statementAndChildren st = Array.cons st case st of
    PhpIf _ t e -> allStatements t <> allStatements e
    PhpSwitch _ cases d -> Array.concatMap (\cs -> allStatements cs.stmts) cases <> fromMaybe [] d
    PhpWhile _ body -> allStatements body
    _ -> []
  collect acc st = case st of
    PhpAssign name e -> Map.insert name
      ( case Map.lookup name acc of
          Nothing -> Just e
          Just _ -> Nothing
      )
      acc
    _ -> acc

-- | Rebuilds of owned nodes become in-place updates.
-- | 1. Single-node same-slot rebuilds (works for any private class set).
-- | 2. General linear tree-restructuring reuse (when a closed region has a
-- |    single non-nullary private class `cls`, so every non-null owned tree
-- |    node is proven to have class `cls`).
mutateRebuilds
  :: Map String (Set Int) -> Set String -> Array String -> Array PhpExpr -> Array PhpExpr
mutateRebuilds byRef privateClasses promoted body =
  rewriteList [] body
  where
  assigns = collectAssigns body
  singleClass = case Set.toUnfoldable privateClasses :: Array String of
    [ cls ] -> Just cls
    _ -> Nothing

  rewriteList :: Array PhpExpr -> Array PhpExpr -> Array PhpExpr
  rewriteList initNonNull ss = (foldl step { nonNull: initNonNull, out: [] } ss).out
    where
    step acc st =
      let
        emitted = rewriteOne acc.nonNull st
        nextNonNull = Array.nubEq (acc.nonNull <> postNonNull st)
      in
        { nonNull: nextNonNull, out: acc.out <> emitted }

  rewriteOne :: Array PhpExpr -> PhpExpr -> Array PhpExpr
  rewriteOne nonNull st = case st of
    PhpAssign res expr@(PhpNew cls args) | Set.member cls privateClasses ->
      case findMutation assigns args of
        Just m -> m.writes <> [ PhpAssign res (PhpVar m.node) ]
        Nothing -> case singleClass of
          Just c | c == cls -> case tryReuseTree byRef assigns nonNull promoted c expr of
            Just { stmts, result } -> stmts <> [ PhpAssign res result ]
            Nothing -> [ st ]
          _ -> [ st ]
    PhpReturn expr@(PhpNew cls args) | Set.member cls privateClasses ->
      case findMutation assigns args of
        Just m -> m.writes <> [ PhpReturn (PhpVar m.node) ]
        Nothing -> case singleClass of
          Just c | c == cls -> case tryReuseTree byRef assigns nonNull promoted c expr of
            Just { stmts, result } -> stmts <> [ PhpReturn result ]
            Nothing -> [ st ]
          _ -> [ st ]
    PhpIf cond t e ->
      let
        thenNonNull = Array.nubEq (nonNull <> extractNonNull privateClasses cond)
      in
        [ PhpIf cond (rewriteList thenNonNull t) (rewriteList nonNull e) ]
    PhpSwitch subj cases mbDef ->
      [ PhpSwitch subj
          (map (\c -> c { stmts = rewriteList nonNull c.stmts }) cases)
          (map (rewriteList nonNull) mbDef)
      ]
    PhpWhile cond wBody ->
      let
        bodyNonNull = Array.nubEq (nonNull <> extractNonNull privateClasses cond)
      in
        [ PhpWhile cond (rewriteList bodyNonNull wBody) ]
    other -> [ other ]

  -- If `if ($x === null) { return ...; }` unconditionally exits, then `$x` is
  -- proven non-null in all following statements of the same block.
  postNonNull = case _ of
    PhpIf cond t [] | endsWithExit t -> extractNullChecked cond
    _ -> []

  endsWithExit ss = case Array.last ss of
    Just (PhpReturn _) -> true
    Just (PhpThrow _) -> true
    Just (PhpGoto _) -> true
    _ -> false

  extractNullChecked = case _ of
    PhpBinOp "===" e PhpNull -> [ e ]
    PhpBinOp "===" e (PhpRaw "null") -> [ e ]
    PhpBinOp "===" PhpNull e -> [ e ]
    PhpBinOp "===" (PhpRaw "null") e -> [ e ]
    _ -> []

  findMutation table args = Array.head (Array.mapMaybe (tryParam table args) promoted)

  tryParam table args p =
    let
      entries = Array.mapWithIndex
        ( \j arg -> case arg of
            PhpVar v -> case Map.lookup v table of
              Just (Just e) -> Just (Tuple j e)
              _ -> Nothing
            _ -> Nothing
        )
        args
      pairs = Array.mapMaybe identity entries
    in
      if Array.length pairs /= Array.length args then Nothing
      else if Array.all (\(Tuple j e) -> hasAccessor p j e && not (otherAccessor p j e)) pairs then
        let
          writes = Array.mapMaybe
            ( \(Tuple j e) ->
                if e == fieldAccessor p j then Nothing
                else Just (PhpAssignExpr (fieldAccessor p j) (localAt args j))
            )
            pairs
        in
          Just { node: p, writes }
      else Nothing

  hasAccessor p j e = e == fieldAccessor p j || Array.any (hasAccessor p j) (exprChildren e)

  otherAccessor p j e = case e of
    PhpPropertyAccess (PhpVar q) f | q == p -> f /= ("value" <> show j)
    PhpArrayIndex (PhpVar q) (PhpInt f) | q == p -> f /= j
    _ -> Array.any (otherAccessor p j) (exprChildren e)

  localAt args j = case Array.index args j of
    Just (PhpVar v) -> PhpVar v
    _ -> PhpNull

extractNonNull :: Set String -> PhpExpr -> Array PhpExpr
extractNonNull privateClasses = go
  where
  go = case _ of
    PhpBinOp "&&" a b -> go a <> go b
    PhpBinOp "!==" e PhpNull -> [ e ]
    PhpBinOp "!==" e (PhpRaw "null") -> [ e ]
    PhpBinOp "!==" PhpNull e -> [ e ]
    PhpBinOp "!==" (PhpRaw "null") e -> [ e ]
    PhpInstanceOf e cls | Set.member cls privateClasses -> [ e ]
    _ -> []

--------------------------------------------------------------------------------
-- General linear owned-node reuse for multi-node & single-node restructurings
--------------------------------------------------------------------------------

data AllocTree
  = AllocLeaf PhpExpr
  | AllocNode Int (Array AllocTree)

type AllocInfo =
  { id :: Int
  , args :: Array AllocTree
  }

parseAllocTree :: String -> PhpExpr -> Maybe { tree :: AllocTree, nodes :: Array AllocInfo }
parseAllocTree cls root =
  let
    res = go 0 root
  in
    case res of
      Just r | not (Array.null r.nodes) -> Just { tree: r.tree, nodes: r.nodes }
      _ -> Nothing
  where
  go nextId = case _ of
    PhpNew c args
      | c == cls -> do
          children <- goArray nextId args
          let myId = children.next
          let myTree = AllocNode myId children.trees
          let myInfo = { id: myId, args: children.trees }
          Just { tree: myTree, nodes: Array.snoc children.nodes myInfo, next: myId + 1 }
      | otherwise -> Nothing
    other ->
      if containsAnyNew other then Nothing
      else Just { tree: AllocLeaf other, nodes: [], next: nextId }

  goArray nid xs = foldl step (Just { trees: [], nodes: [], next: nid }) xs
    where
    step accM el = do
      acc <- accM
      r <- go acc.next el
      pure { trees: Array.snoc acc.trees r.tree, nodes: acc.nodes <> r.nodes, next: r.next }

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
  let readBases = Array.nubEq (Array.concatMap collectFieldBases leaves)
  -- Gather proven uniquely-owned, proven non-null `cls` nodes in scope.
  let
    -- 1. Promoted parameters proven non-null (either via `!== null` or read via fields).
    ownedParams = Array.mapMaybe
      ( \p ->
          let
            vp = PhpVar p
          in
            if Array.elem vp nonNull || hasLocalFieldRead assigns p leaves then Just vp
            else Nothing
      )
      promoted
    -- 2. Locals bound to a promoted-call result (owning return value) or a child
    --    field of a promoted param, proven non-null and of class `cls`.
    ownedLocals = Array.mapMaybe
      ( \(Tuple name mbRhs) -> case mbRhs of
          Just rhs ->
            let
              vn = PhpVar name
              isOwnedCall = isOwnedCallResult byRef promoted rhs
              isOwnedChildField = case rhs of
                PhpPropertyAccess (PhpVar p) _ -> Array.elem p promoted
                _ -> false
            in
              if isOwnedCall && Array.elem vn nonNull then Just vn
              else if isOwnedChildField && Array.elem vn nonNull && Array.elem vn readBases then
                Just vn
              else Nothing
          Nothing -> Nothing
      )
      (Map.toUnfoldable assigns :: Array (Tuple String (Maybe PhpExpr)))
    -- 3. Deconstructed child paths `base->valueK` (depth 1 from owned roots) that
    --    are both proven non-null AND have at least one field read in `leaves`
    --    (proving they are `cls` instances, not scalar fields).
    baseRoots = Array.nubEq (ownedParams <> ownedLocals)
    -- Skip `p->valueK` if a local in `ownedLocals` already aliases `p->valueK`.
    aliasedChildExprs = Array.mapMaybe
      ( \v -> case v of
          PhpVar name -> case Map.lookup name assigns of
            Just (Just rhs) -> Just rhs
            _ -> Nothing
          _ -> Nothing
      )
      ownedLocals
    ownedChildren = Array.filter
      ( \cand -> case cand of
          PhpPropertyAccess base _ ->
            Array.elem base baseRoots
              && Array.elem cand nonNull
              && not (Array.elem cand aliasedChildExprs)
          _ -> false
      )
      readBases
    pool = Array.nubEq (baseRoots <> ownedChildren)
    -- Keep ONLY strictly dead nodes: never returned whole as a leaf and never
    -- strictly inside an ancestor returned whole as a leaf.
    deadPool = Array.filter (\node -> not (isAliveInLeaves assigns leaves node)) pool
  if Array.null deadPool then Nothing
  else
    let
      -- Greedily assign each `AllocInfo` the dead node maximizing matching unchanged fields.
      matched = greedyMatch assigns parsed.nodes deadPool
    in
      if Map.isEmpty matched then Nothing
      else Just (emitReuseStmts cls assigns parsed.tree parsed.nodes matched)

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
isAliveInLeaves assigns leaves node = any (\leaf -> leaf == node || isAncestorOf assigns leaf node)
  leaves

isAncestorOf :: Assigns -> PhpExpr -> PhpExpr -> Boolean
isAncestorOf assigns anc desc = case desc of
  PhpPropertyAccess inner _ -> inner == anc || isAncestorOf assigns anc inner
  PhpVar v -> case Map.lookup v assigns of
    Just (Just (PhpPropertyAccess inner _)) -> inner == anc || isAncestorOf assigns anc inner
    _ -> false
  _ -> false

-- | True when `argExpr` is provably already stored in field `j` of `node`.
isUnchangedField :: Assigns -> PhpExpr -> Int -> PhpExpr -> Boolean
isUnchangedField assigns node j argExpr =
  let
    expected = PhpPropertyAccess node ("value" <> show j)
  in
    argExpr == expected || case argExpr of
      PhpVar v -> case Map.lookup v assigns of
        Just (Just rhs) -> rhs == expected
        _ -> false
      _ -> false

greedyMatch
  :: Assigns -> Array AllocInfo -> Array PhpExpr -> Map Int PhpExpr
greedyMatch assigns nodes deadPool =
  let
    -- Score every (allocId, poolIdx) pair by unchanged-field count, pick best pairs greedily.
    pairs = Array.concatMap
      ( \info ->
          Array.mapWithIndex
            ( \pIdx node ->
                let
                  score = Array.length
                    ( Array.mapMaybe identity
                        ( Array.mapWithIndex
                            ( \j child -> case child of
                                AllocLeaf leafExpr | isUnchangedField assigns node j leafExpr ->
                                  Just unit
                                _ -> Nothing
                            )
                            info.args
                        )
                    )
                in
                  { allocId: info.id, pIdx, node, score }
            )
            deadPool
      )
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

emitReuseStmts
  :: String
  -> Assigns
  -> AllocTree
  -> Array AllocInfo
  -> Map Int PhpExpr
  -> { stmts :: Array PhpExpr, result :: PhpExpr }
emitReuseStmts cls assigns rootTree nodes matched =
  let
    -- Step 1: Assign each matched compound node expression to a fresh local `$__rn_<id>`,
    -- while keeping simple `PhpVar` nodes directly (we never reassign the variable itself,
    -- only its properties after all reads are staged).
    nodePlan = foldl
      ( \acc info -> case Map.lookup info.id matched of
          Nothing -> acc
          Just nodeExpr -> case nodeExpr of
            PhpVar v -> acc { varMap = Map.insert info.id v acc.varMap }
            _ ->
              let
                rnVar = "__rn_" <> show info.id
              in
                { varMap: Map.insert info.id rnVar acc.varMap
                , captures: Array.snoc acc.captures (PhpAssign rnVar nodeExpr)
                }
      )
      { varMap: Map.empty :: Map Int String, captures: [] :: Array PhpExpr }
      nodes

    -- Step 2: Stage any leaf expression (in both matched and unmatched nodes) that
    -- reads an object property into a fresh temp `$__rv_<k>` BEFORE any mutation occurs.
    leafPlan = foldl
      ( \acc info ->
          foldl
            ( \acc2 (Tuple j child) -> case child of
                AllocLeaf leafExpr
                  | maybeChanged info.id j leafExpr
                  , needsStaging leafExpr ->
                      let
                        rvVar = "__rv_" <> show acc2.next
                      in
                        { next: acc2.next + 1
                        , saves: Array.snoc acc2.saves (PhpAssign rvVar leafExpr)
                        , leafMap: Map.insert (Tuple info.id j) (PhpVar rvVar) acc2.leafMap
                        }
                _ -> acc2
            )
            acc
            (Array.mapWithIndex Tuple info.args)
      )
      { next: 0, saves: [] :: Array PhpExpr, leafMap: Map.empty :: Map (Tuple Int Int) PhpExpr }
      nodes

    maybeChanged allocId j leafExpr = case Map.lookup allocId matched of
      Just nodeExpr -> not (isUnchangedField assigns nodeExpr j leafExpr)
      Nothing -> true

    -- Step 3: Render each AllocTree child into its final expression, and emit field writes.
    renderTree = case _ of
      AllocLeaf e -> e
      AllocNode id args -> case Map.lookup id nodePlan.varMap of
        Just v -> PhpVar v
        Nothing -> PhpNew cls
          ( Array.mapWithIndex
              ( \j child -> case child of
                  AllocLeaf leafExpr ->
                    fromMaybe leafExpr (Map.lookup (Tuple id j) leafPlan.leafMap)
                  other -> renderTree other
              )
              args
          )

    writeStmts = Array.concatMap
      ( \info -> case Map.lookup info.id matched, Map.lookup info.id nodePlan.varMap of
          Just nodeExpr, Just rnVar ->
            Array.mapMaybe identity
              ( Array.mapWithIndex
                  ( \j child -> case child of
                      AllocLeaf leafExpr | isUnchangedField assigns nodeExpr j leafExpr ->
                        Nothing
                      AllocLeaf leafExpr ->
                        let
                          valExpr = fromMaybe leafExpr
                            (Map.lookup (Tuple info.id j) leafPlan.leafMap)
                        in
                          Just
                            ( PhpAssignExpr (PhpPropertyAccess (PhpVar rnVar) ("value" <> show j))
                                valExpr
                            )
                      AllocNode childId _ ->
                        case Map.lookup childId matched of
                          Just childNodeExpr | isUnchangedField assigns nodeExpr j childNodeExpr ->
                            Nothing
                          _ ->
                            Just
                              ( PhpAssignExpr (PhpPropertyAccess (PhpVar rnVar) ("value" <> show j))
                                  (renderTree (AllocNode childId (childArgsOf childId)))
                              )
                  )
                  info.args
              )
          _, _ -> []
      )
      nodes

    childArgsOf cid = case Array.find (\n -> n.id == cid) nodes of
      Just n -> n.args
      Nothing -> []
  in
    { stmts: nodePlan.captures <> leafPlan.saves <> writeStmts
    , result: renderTree rootTree
    }
  where
  needsStaging = case _ of
    PhpInt _ -> false
    PhpNumber _ -> false
    PhpString _ -> false
    PhpBoolean _ -> false
    PhpNull -> false
    PhpRaw "null" -> false
    PhpVar _ -> false
    _ -> true
