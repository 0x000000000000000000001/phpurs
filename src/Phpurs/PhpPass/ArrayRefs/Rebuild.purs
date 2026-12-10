-- | Rewrite owned-node rebuilds (both single-node slot updates and multi-node
-- | linear tree restructurings such as rotations) into staged in-place field
-- | writes. Relies on `ArrayRefs`'s sound uniqueness & no-DAG proofs.
module Phpurs.PhpPass.ArrayRefs.Rebuild
  ( mutateRebuilds
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (blockTerminates)
import Phpurs.PhpPass.ArrayRefs.CallSites (statementsIn)
import Phpurs.PhpPass.ArrayRefs.Reuse (Assigns, tryReuseTree)
import Phpurs.PhpPass.ArrayRefs.Support (exprChildren, fieldAccessor)

type RebuildCtx =
  { byRef :: Map String (Set Int)
  , privateClasses :: Set String
  , promoted :: Array String
  , assigns :: Assigns
  , singleClass :: Maybe String
  }

collectAssigns :: Array PhpExpr -> Assigns
collectAssigns statements = Array.foldl collect Map.empty (statementsIn statements)
  where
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
  rewriteList ctx [] body
  where
  singleClass = case Set.toUnfoldable privateClasses :: Array String of
    [ cls ] -> Just cls
    _ -> Nothing
  ctx = { byRef, privateClasses, promoted, assigns: collectAssigns body, singleClass }

rewriteList :: RebuildCtx -> Array PhpExpr -> Array PhpExpr -> Array PhpExpr
rewriteList ctx initNonNull ss = (foldl step { nonNull: initNonNull, out: [] } ss).out
  where
  step acc st =
    let
      emitted = rewriteOne ctx acc.nonNull st
      nextNonNull = Array.nubEq (acc.nonNull <> postNonNull st)
    in
      { nonNull: nextNonNull, out: acc.out <> emitted }

rewriteOne :: RebuildCtx -> Array PhpExpr -> PhpExpr -> Array PhpExpr
rewriteOne ctx nonNull st = case st of
  PhpAssign res expr@(PhpNew cls args) | Set.member cls ctx.privateClasses ->
    rewriteAlloc ctx nonNull (PhpAssign res) st expr cls args
  PhpReturn expr@(PhpNew cls args) | Set.member cls ctx.privateClasses ->
    rewriteAlloc ctx nonNull PhpReturn st expr cls args
  PhpIf cond t e ->
    let
      thenNonNull = Array.nubEq (nonNull <> extractNonNull ctx.privateClasses cond)
    in
      [ PhpIf cond (rewriteList ctx thenNonNull t) (rewriteList ctx nonNull e) ]
  PhpSwitch subj cases mbDef ->
    [ PhpSwitch subj
        (map (\c -> c { stmts = rewriteList ctx nonNull c.stmts }) cases)
        (map (rewriteList ctx nonNull) mbDef)
    ]
  PhpWhile cond wBody ->
    let
      bodyNonNull = Array.nubEq (nonNull <> extractNonNull ctx.privateClasses cond)
    in
      [ PhpWhile cond (rewriteList ctx bodyNonNull wBody) ]
  PhpTryCatch tryB errVar catchB ->
    [ PhpTryCatch (rewriteList ctx nonNull tryB) errVar (rewriteList ctx nonNull catchB) ]
  other -> [ other ]

rewriteAlloc
  :: RebuildCtx
  -> Array PhpExpr
  -> (PhpExpr -> PhpExpr)
  -> PhpExpr
  -> PhpExpr
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
rewriteAlloc ctx nonNull wrap st expr cls args =
  case findMutation ctx.promoted ctx.assigns args of
    Just m -> m.writes <> [ wrap (PhpVar m.node) ]
    Nothing -> case ctx.singleClass of
      Just c | c == cls ->
        case tryReuseTree ctx.byRef ctx.assigns nonNull ctx.promoted c expr of
          Just { stmts, result } -> stmts <> [ wrap result ]
          Nothing -> [ st ]
      _ -> [ st ]

-- | If `if ($x === null) { return ...; }` unconditionally exits, then `$x` is
-- | proven non-null in all following statements of the same block.
postNonNull :: PhpExpr -> Array PhpExpr
postNonNull = case _ of
  PhpIf cond t [] | blockTerminates t -> extractNullChecked cond
  _ -> []

extractNullChecked :: PhpExpr -> Array PhpExpr
extractNullChecked = case _ of
  PhpBinOp "===" e PhpNull -> [ e ]
  PhpBinOp "===" e (PhpRaw "null") -> [ e ]
  PhpBinOp "===" PhpNull e -> [ e ]
  PhpBinOp "===" (PhpRaw "null") e -> [ e ]
  _ -> []

findMutation
  :: Array String -> Assigns -> Array PhpExpr -> Maybe { node :: String, writes :: Array PhpExpr }
findMutation promoted table args = Array.head (Array.mapMaybe (tryParam table args) promoted)

tryParam
  :: Assigns -> Array PhpExpr -> String -> Maybe { node :: String, writes :: Array PhpExpr }
tryParam table args p =
  let
    entries = Array.mapWithIndex
      ( \j arg -> case arg of
          PhpVar v -> case Map.lookup v table of
            Just (Just e) -> Just { j, v, e }
            _ -> Nothing
          _ -> Nothing
      )
      args
    pairs = Array.mapMaybe identity entries
  in
    if Array.length pairs /= Array.length args then Nothing
    else if
      Array.all (\entry -> hasAccessor p entry.j entry.e && not (otherAccessor p entry.j entry.e))
        pairs then
      let
        writes = Array.mapMaybe
          ( \entry ->
              if entry.e == fieldAccessor p entry.j then Nothing
              else Just (PhpAssignExpr (fieldAccessor p entry.j) (PhpVar entry.v))
          )
          pairs
      in
        Just { node: p, writes }
    else Nothing

hasAccessor :: String -> Int -> PhpExpr -> Boolean
hasAccessor p j e = e == fieldAccessor p j || Array.any (hasAccessor p j) (exprChildren e)

otherAccessor :: String -> Int -> PhpExpr -> Boolean
otherAccessor p j = case _ of
  PhpPropertyAccess (PhpVar q) f | q == p -> f /= ("value" <> show j)
  PhpArrayIndex (PhpVar q) (PhpInt f) | q == p -> f /= j
  e -> Array.any (otherAccessor p j) (exprChildren e)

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
