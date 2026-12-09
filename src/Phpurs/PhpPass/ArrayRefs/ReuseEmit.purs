-- | Stage property captures, leaf temporaries, and in-place field writes for
-- | owned-node tree reuse planned by `Phpurs.PhpPass.ArrayRefs.Reuse`.
module Phpurs.PhpPass.ArrayRefs.ReuseEmit
  ( AllocInfo
  , AllocTree(..)
  , Assigns
  , emitReuseStmts
  , isUnchangedField
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))

-- | Unique local assignments of a body; an ambiguous local maps to Nothing.
type Assigns = Map String (Maybe PhpExpr)

data AllocTree
  = AllocLeaf PhpExpr
  | AllocNode Int (Array AllocTree)

type AllocInfo =
  { id :: Int
  , args :: Array AllocTree
  }

type NodePlan =
  { varMap :: Map Int String
  , captures :: Array PhpExpr
  }

type LeafPlan =
  { next :: Int
  , saves :: Array PhpExpr
  , leafMap :: Map (Tuple Int Int) PhpExpr
  }

type EmitCtx =
  { cls :: String
  , assigns :: Assigns
  , nodes :: Array AllocInfo
  , matched :: Map Int PhpExpr
  , varMap :: Map Int String
  , leafMap :: Map (Tuple Int Int) PhpExpr
  }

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

emitReuseStmts
  :: String
  -> Assigns
  -> AllocTree
  -> Array AllocInfo
  -> Map Int PhpExpr
  -> { stmts :: Array PhpExpr, result :: PhpExpr }
emitReuseStmts cls assigns rootTree nodes matched =
  let
    nodePlan = planNodes nodes matched
    leafPlan = stageLeaves assigns matched nodes
    ctx =
      { cls
      , assigns
      , nodes
      , matched
      , varMap: nodePlan.varMap
      , leafMap: leafPlan.leafMap
      }
    writeStmts = Array.concatMap (emitNodeWrites ctx) nodes
  in
    { stmts: nodePlan.captures <> leafPlan.saves <> writeStmts
    , result: renderTree ctx rootTree
    }

-- | Assign each matched compound node expression to a fresh local `$__rn_<id>`,
-- | keeping simple `PhpVar` nodes directly (we never reassign the variable itself,
-- | only its properties after all reads are staged).
planNodes :: Array AllocInfo -> Map Int PhpExpr -> NodePlan
planNodes nodes matched = foldl step { varMap: Map.empty, captures: [] } nodes
  where
  step acc info = case Map.lookup info.id matched of
    Nothing -> acc
    Just (PhpVar v) -> acc { varMap = Map.insert info.id v acc.varMap }
    Just nodeExpr ->
      let
        rnVar = "__rn_" <> show info.id
      in
        { varMap: Map.insert info.id rnVar acc.varMap
        , captures: Array.snoc acc.captures (PhpAssign rnVar nodeExpr)
        }

-- | Stage any leaf expression (in both matched and unmatched nodes) that reads
-- | an object property into a fresh temp `$__rv_<k>` before any mutation occurs.
stageLeaves :: Assigns -> Map Int PhpExpr -> Array AllocInfo -> LeafPlan
stageLeaves assigns matched = foldl stageNode { next: 0, saves: [], leafMap: Map.empty }
  where
  stageNode acc info = foldl (stageChild info.id) acc (Array.mapWithIndex Tuple info.args)

  stageChild allocId acc (Tuple j child) = case child of
    AllocLeaf leafExpr | maybeChanged allocId j leafExpr && needsStaging leafExpr ->
      let
        rvVar = "__rv_" <> show acc.next
      in
        { next: acc.next + 1
        , saves: Array.snoc acc.saves (PhpAssign rvVar leafExpr)
        , leafMap: Map.insert (Tuple allocId j) (PhpVar rvVar) acc.leafMap
        }
    _ -> acc

  maybeChanged allocId j leafExpr = case Map.lookup allocId matched of
    Just nodeExpr -> not (isUnchangedField assigns nodeExpr j leafExpr)
    Nothing -> true

renderTree :: EmitCtx -> AllocTree -> PhpExpr
renderTree ctx = case _ of
  AllocLeaf e -> e
  AllocNode id args -> case Map.lookup id ctx.varMap of
    Just v -> PhpVar v
    Nothing -> PhpNew ctx.cls (Array.mapWithIndex (renderArg id) args)
  where
  renderArg id j = case _ of
    AllocLeaf leafExpr -> fromMaybe leafExpr (Map.lookup (Tuple id j) ctx.leafMap)
    other -> renderTree ctx other

emitNodeWrites :: EmitCtx -> AllocInfo -> Array PhpExpr
emitNodeWrites ctx info = case Map.lookup info.id ctx.matched, Map.lookup info.id ctx.varMap of
  Just nodeExpr, Just rnVar ->
    Array.mapMaybe identity
      (Array.mapWithIndex (emitFieldWrite ctx info.id nodeExpr rnVar) info.args)
  _, _ -> []

emitFieldWrite :: EmitCtx -> Int -> PhpExpr -> String -> Int -> AllocTree -> Maybe PhpExpr
emitFieldWrite ctx allocId nodeExpr rnVar j = case _ of
  AllocLeaf leafExpr | isUnchangedField ctx.assigns nodeExpr j leafExpr -> Nothing
  AllocLeaf leafExpr ->
    let
      valExpr = fromMaybe leafExpr (Map.lookup (Tuple allocId j) ctx.leafMap)
    in
      Just (PhpAssignExpr (PhpPropertyAccess (PhpVar rnVar) ("value" <> show j)) valExpr)
  AllocNode childId _ -> case Map.lookup childId ctx.matched of
    Just childNodeExpr | isUnchangedField ctx.assigns nodeExpr j childNodeExpr -> Nothing
    _ ->
      Just
        ( PhpAssignExpr (PhpPropertyAccess (PhpVar rnVar) ("value" <> show j))
            (renderTree ctx (AllocNode childId (childArgsOf ctx.nodes childId)))
        )

childArgsOf :: Array AllocInfo -> Int -> Array AllocTree
childArgsOf nodes cid = case Array.find (\n -> n.id == cid) nodes of
  Just n -> n.args
  Nothing -> []

needsStaging :: PhpExpr -> Boolean
needsStaging = case _ of
  PhpInt _ -> false
  PhpNumber _ -> false
  PhpString _ -> false
  PhpBoolean _ -> false
  PhpNull -> false
  PhpRaw "null" -> false
  PhpVar _ -> false
  _ -> true
