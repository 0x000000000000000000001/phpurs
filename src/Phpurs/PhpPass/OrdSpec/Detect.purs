-- | Phase A (interprocedural comparator-parameter fixpoint) and Phase B
-- | (leading `$c = ($dict)->{'compare'}` loop) detection for `OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Detect
  ( extractFnInfo
  , findLeadingExtractSpecs
  , findSpecMap
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
import Phpurs.PhpPass.OrdSpec.Support
  ( FnInfo
  , LeadingSpec
  , SpecTarget
  , cloneSuffix
  , containsLoop
  , isAssignedInStmts
  , isCapturedInStmts
  , mentionsVarInStmts
  )
import Phpurs.PhpPass.OrdSpec.Validate
  ( hasDirectOrdUse
  , isValidComparatorParam
  , isValidComparatorStmts
  , peerCallsOf
  )

extractFnInfo :: String -> Set String -> PhpDecl -> Maybe FnInfo
extractFnInfo modPrefix existingIds decl =
  let
    cloneId = decl.identifier <> cloneSuffix
  in
    if Set.member cloneId existingIds then Nothing
    else case String.stripPrefix (Pattern modPrefix) decl.identifier of
      Nothing -> Nothing
      Just localName -> case decl.expression of
        PhpNativeFunction funcName args retType body
          | A.length args >= 2 && not (A.any (\a -> a.type_ == "&") args) && not (hasTryCatch body) ->
              Just { declId: decl.identifier, localName, funcName, args, retType, body }
        PhpUncurriedFunction funcName args retType body
          | A.length args >= 2 && not (A.any (\a -> a.type_ == "&") args) && not (hasTryCatch body) ->
              Just { declId: decl.identifier, localName, funcName, args, retType, body }
        PhpPrivateFunction funcName args retType body
          | A.length args >= 2 && not (A.any (\a -> a.type_ == "&") args) && not (hasTryCatch body) ->
              Just { declId: decl.identifier, localName, funcName, args, retType, body }
        _ -> Nothing
  where
  hasTryCatch = any go
    where
    go = case _ of
      PhpTryCatch _ _ _ -> true
      PhpFunction _ _ _ _ -> false
      PhpCompactFunction _ _ _ _ -> false
      other -> any go (children other)

-- | Greatest fixed point finding `(declId, paramIdx)` pairs whose comparator
-- | parameter is exclusively consumed by valid `Ordering` tests or forwarded
-- | to specialized peers in the same module.
findSpecMap
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Array FnInfo
  -> Map String SpecTarget
findSpecMap ns localToId fnMap fnList =
  let
    validAll = solveCandidateFixpoint ns localToId fnMap (initCandidates fnList)
    picked = pickSingleTargets fnMap validAll
    pickedSingle = recheckSingleTargets ns localToId fnMap picked
  in
    filterHotDirectTargets ns localToId fnMap pickedSingle

initCandidates :: Array FnInfo -> Map String (Set Int)
initCandidates fnList = Map.fromFoldable (A.mapMaybe candidateFor fnList)
  where
  candidateFor fn =
    let
      idxs = A.mapMaybe identity
        ( A.mapWithIndex
            ( \i a ->
                if
                  not (isAssignedInStmts a.name fn.body)
                    && not (isCapturedInStmts a.name fn.body)
                    && mentionsVarInStmts a.name fn.body then Just i
                else Nothing
            )
            fn.args
        )
    in
      if A.null idxs then Nothing else Just (Tuple fn.declId (Set.fromFoldable idxs))

solveCandidateFixpoint
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String (Set Int)
  -> Map String (Set Int)
solveCandidateFixpoint ns localToId fnMap = fixpoint
  where
  step cands = Map.fromFoldable
    (A.mapMaybe (pruneEntry cands) (Map.toUnfoldable cands :: Array (Tuple String (Set Int))))

  pruneEntry cands (Tuple declId idxs) = case Map.lookup declId fnMap of
    Nothing -> Nothing
    Just fn ->
      let
        validIdxs = Set.filter
          ( \i -> case A.index fn.args i of
              Nothing -> false
              Just a -> isValidComparatorParam ns localToId fnMap cands fn a.name
          )
          idxs
      in
        if Set.isEmpty validIdxs then Nothing else Just (Tuple declId validIdxs)

  fixpoint cur =
    let
      next = step cur
    in
      if next == cur then cur else fixpoint next

-- | Pick at most one comparator parameter per function (prefer one that
-- | directly performs an Ordering comparison, else the first valid index).
pickSingleTargets :: Map String FnInfo -> Map String (Set Int) -> Map String SpecTarget
pickSingleTargets fnMap validAll = Map.fromFoldable
  (A.mapMaybe pickOne (Map.toUnfoldable validAll :: Array (Tuple String (Set Int))))
  where
  pickOne (Tuple declId idxs) = case Map.lookup declId fnMap of
    Nothing -> Nothing
    Just fn ->
      let
        arr = Set.toUnfoldable idxs :: Array Int
        directIdx = A.find
          ( \i -> case A.index fn.args i of
              Just a -> hasDirectOrdUse a.name fn.body
              Nothing -> false
          )
          arr
        chosen = case directIdx of
          Just i -> Just i
          Nothing -> A.head arr
      in
        map (\i -> Tuple declId { paramIdx: i, localName: fn.localName, arity: A.length fn.args })
          chosen

-- | Re-validate after committing to a single parameter per function.
recheckSingleTargets
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String SpecTarget
  -> Map String SpecTarget
recheckSingleTargets ns localToId fnMap = go
  where
  go cur =
    let
      asSets = map (\t -> Set.singleton t.paramIdx) cur
      next = Map.fromFoldable
        (A.filter (isStillValid asSets) (Map.toUnfoldable cur :: Array (Tuple String SpecTarget)))
    in
      if Map.size next == Map.size cur then cur else go next

  isStillValid asSets (Tuple declId t) = case Map.lookup declId fnMap of
    Nothing -> false
    Just fn -> case A.index fn.args t.paramIdx of
      Nothing -> false
      Just a -> isValidComparatorParam ns localToId fnMap asSets fn a.name

-- | Keep only functions that reach at least one direct Ordering comparison
-- | AND belong to a component with a loop or recursion (avoiding bloat on
-- | trivial 1-call non-recursive helpers).
filterHotDirectTargets
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String SpecTarget
  -> Map String SpecTarget
filterHotDirectTargets ns localToId fnMap pickedSingle =
  let
    entries = Map.toUnfoldable pickedSingle :: Array (Tuple String SpecTarget)
    edges = buildPeerEdges ns localToId fnMap pickedSingle entries
    hasDirect = Set.fromFoldable
      ( A.mapMaybe
          ( \(Tuple declId t) -> case Map.lookup declId fnMap of
              Just fn -> case A.index fn.args t.paramIdx of
                Just a | hasDirectOrdUse a.name fn.body -> Just declId
                _ -> Nothing
              Nothing -> Nothing
          )
          entries
      )
    hasLoop = Set.fromFoldable
      ( A.mapMaybe
          ( \(Tuple declId _) -> case Map.lookup declId fnMap of
              Just fn | containsLoop fn.body -> Just declId
              _ -> Nothing
          )
          entries
      )
    recursOrLoops = Set.union hasLoop
      ( Set.fromFoldable
          (A.filter (canReachSelf edges) (Set.toUnfoldable (Map.keys pickedSingle) :: Array String))
      )
    keepIds = Set.intersection (reachesSeeds edges hasDirect) (reachesSeeds edges recursOrLoops)
  in
    Map.fromFoldable (A.filter (\(Tuple id _) -> Set.member id keepIds) entries)

buildPeerEdges
  :: Array String
  -> Map String String
  -> Map String FnInfo
  -> Map String SpecTarget
  -> Array (Tuple String SpecTarget)
  -> Map String (Set String)
buildPeerEdges ns localToId fnMap pickedSingle entries = Map.fromFoldable
  ( A.mapMaybe
      ( \(Tuple declId t) -> case Map.lookup declId fnMap of
          Just fn -> case A.index fn.args t.paramIdx of
            Just a -> Just (Tuple declId (peerCallsOf ns localToId pickedSingle a.name fn.body))
            Nothing -> Nothing
          Nothing -> Nothing
      )
      entries
  )

reachesSeeds :: Map String (Set String) -> Set String -> Set String
reachesSeeds edges = go
  where
  edgeList = Map.toUnfoldable edges :: Array (Tuple String (Set String))
  go acc =
    let
      added = Set.fromFoldable
        ( A.mapMaybe
            ( \(Tuple src dsts) ->
                if not (Set.member src acc) && any (\d -> Set.member d acc) dsts then Just src
                else Nothing
            )
            edgeList
        )
      next = Set.union acc added
    in
      if Set.size next == Set.size acc then acc else go next

-- | A node is recursive if it can reach itself along `edges` in >= 1 step.
canReachSelf :: Map String (Set String) -> String -> Boolean
canReachSelf edges start = go Set.empty (fromMaybe Set.empty (Map.lookup start edges))
  where
  go visited frontier
    | Set.isEmpty frontier = false
    | Set.member start frontier = true
    | otherwise =
        let
          visited' = Set.union visited frontier
          next = foldl
            (\acc n -> Set.union acc (fromMaybe Set.empty (Map.lookup n edges)))
            Set.empty
            (Set.toUnfoldable frontier :: Array String)
        in
          go visited' (Set.difference next visited')

-- | Phase B: detect functions whose first statement extracts `$c = ($dict)->{'compare'}`
-- | and uses `$c` exclusively in `Ordering` tests / specialized peer calls inside a loop.
findLeadingExtractSpecs
  :: Array String
  -> Map String String
  -> Map String SpecTarget
  -> Array FnInfo
  -> Map String LeadingSpec
findLeadingExtractSpecs ns localToId specA fnList =
  let
    specASets = map (\t -> Set.singleton t.paramIdx) specA
    fnMap = Map.fromFoldable (map (\f -> Tuple f.declId f) fnList)
  in
    Map.fromFoldable (A.mapMaybe (checkFn specASets fnMap) fnList)
  where
  checkFn specASets fnMap fn
    | Map.member fn.declId specA = Nothing
    | otherwise = case A.uncons fn.body of
        Just { head: initStmt@(PhpAssign cVar rhs), tail: restStmts }
          | Just dictParam <- matchCompareAccess rhs
          , A.any (\a -> a.name == dictParam) fn.args
          , not (A.any (\a -> a.name == cVar) fn.args)
          , containsLoop restStmts
          , not (isAssignedInStmts cVar restStmts)
          , not (isCapturedInStmts cVar restStmts)
          , hasDirectOrdUse cVar restStmts
          , isValidComparatorStmts ns localToId fnMap specASets restStmts cVar restStmts ->
              let
                usedArgs = A.filter (\a -> mentionsVarInStmts a.name restStmts) fn.args
              in
                if A.null usedArgs then Nothing
                else Just
                  ( Tuple fn.declId
                      { cVar
                      , usedArgs
                      , initStmt
                      , restStmts
                      , funcName: fn.funcName
                      , localName: fn.localName
                      , retType: fn.retType
                      }
                  )
        _ -> Nothing

  matchCompareAccess = case _ of
    PhpRecordAccess (PhpVar v) "compare" -> Just v
    PhpPropertyAccess (PhpVar v) "compare" -> Just v
    _ -> Nothing
