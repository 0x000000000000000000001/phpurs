-- | Return simplification and local renaming for tail inlining.
module Phpurs.PhpPass.TailInline.Rewrite
  ( compactCopies
  , mapLocals
  , rename
  , renameWithSubst
  , simplifyReturns
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldMap, foldr)
import Data.List (List(..))
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (mapBlocks)
import Phpurs.PhpPass.TailInline.Proof (capturedNames, nodes, readNames, returnLabels)

collapsePairs :: Set.Set String -> Array PhpExpr -> Array PhpExpr
collapsePairs captured xs' = Array.reverse (Array.fromFoldable (go 0 Nil))
  where
  len = Array.length xs'
  go i acc
    | i >= len = acc
    | otherwise = case Array.index xs' i of
        Nothing -> acc
        Just (PhpAssign a v) -> case Array.index xs' (i + 1) of
          Just (PhpReturn (PhpVar b)) | a == b && not (Set.member a captured) ->
            go (i + 2) (Cons (PhpReturn v) acc)
          _ -> go (i + 1) (Cons (PhpAssign a v) acc)
        Just head -> go (i + 1) (Cons head acc)

stripDeadAfterReturn :: Array PhpExpr -> Array PhpExpr
stripDeadAfterReturn block = Array.reverse (Array.fromFoldable (go 0 Nil))
  where
  len = Array.length block
  isLabel (PhpLabel _) = true
  isLabel _ = false
  skipToLabel i
    | i >= len = len
    | otherwise = case Array.index block i of
        Just e | isLabel e -> i
        _ -> skipToLabel (i + 1)
  go i acc
    | i >= len = acc
    | otherwise = case Array.index block i of
        Nothing -> acc
        Just head@(PhpReturn _) -> go (skipToLabel (i + 1)) (Cons head acc)
        Just head@(PhpThrow _) -> go (skipToLabel (i + 1)) (Cons head acc)
        Just head -> go (i + 1) (Cons head acc)

-- Thread only continuations that return one local. This turns generated result
-- assignments/gotos into genuine tail positions without moving expressions.
simplifyReturns :: Array PhpExpr -> Array PhpExpr
simplifyReturns original = clean 4 (settle 16 original)
  where
  captured = Set.fromFoldable (foldMap capturedNames original)
  settle 0 xs = xs
  settle n xs =
    let
      labels = returnLabels xs
      jump (PhpGoto l) = case Map.lookup l labels of
        Just v -> PhpReturn (PhpVar v)
        Nothing -> PhpGoto l
      jump e = e
      go xs' = collapsePairs captured (map (jump <<< mapBlocks go) xs')
      next = go xs
    in
      if next == xs then xs else settle (n - 1) next

  clean 0 xs = xs
  clean n xs =
    let
      ns = Array.concatMap nodes xs
      reads = Set.fromFoldable (foldMap readNames xs)
      jumps = Set.fromFoldable $ Array.mapMaybe
        ( case _ of
            PhpGoto l -> Just l
            _ -> Nothing
        )
        ns
      keep = case _ of
        PhpAssign v PhpNull -> Set.member v reads
        PhpAssign v (PhpRaw "null") -> Set.member v reads
        PhpLabel l -> Set.member l jumps
        _ -> true
      go block = stripDeadAfterReturn (map (mapBlocks go) (Array.filter keep block))
      next = go xs
    in
      if next == xs then xs else clean (n - 1) next

-- Leaf bodies cannot recurse, invoke FFI/callbacks, loop or construct closures.
-- Typed PHP parameters/returns are excluded separately: bypassing their runtime
-- coercions/checks would require additional proof at the call site.
mapLocals :: (String -> PhpExpr) -> (String -> String) -> PhpExpr -> PhpExpr
mapLocals readName writeName = go
  where
  go = case _ of
    PhpVar v -> readName v
    PhpAssign v e -> PhpAssign (writeName v) (go e)
    PhpArray xs -> PhpArray (map go xs)
    PhpAssocArray xs -> PhpAssocArray (map (\x -> x { value = go x.value }) xs)
    PhpPropertyAccess e p -> PhpPropertyAccess (go e) p
    PhpRecordAccess e p -> PhpRecordAccess (go e) p
    PhpArrayIndex e ix -> PhpArrayIndex (go e) (go ix)
    PhpIf c t e -> PhpIf (go c) (map go t) (map go e)
    PhpMatch s cs d -> PhpMatch (go s) (map (\c -> { val: go c.val, body: go c.body }) cs) (go d)
    PhpThrow e -> PhpThrow (go e)
    PhpTernary c t e -> PhpTernary (go c) (go t) (go e)
    PhpReturn e -> PhpReturn (go e)
    PhpBinOp op a b -> PhpBinOp op (go a) (go b)
    PhpUnaryOp op e -> PhpUnaryOp op (go e)
    PhpNew cls args -> PhpNew cls (map go args)
    PhpSwitch s cs d -> PhpSwitch (go s)
      (map (\c -> { matchCases: map go c.matchCases, stmts: map go c.stmts }) cs)
      (map (map go) d)
    PhpInstanceOf e cls -> PhpInstanceOf (go e) cls
    e -> e

rename :: String -> PhpExpr -> PhpExpr
rename prefix = mapLocals (\v -> PhpVar (prefix <> v)) (append prefix)

renameWithSubst :: Map.Map String PhpExpr -> String -> PhpExpr -> PhpExpr
renameWithSubst subst prefix =
  mapLocals
    ( \v -> case Map.lookup v subst of
        Just repl -> repl
        Nothing -> PhpVar (prefix <> v)
    )
    (append prefix)

-- Inline a single-use local/ADT-field read immediately before a return. Only
-- leaf bodies reach this pass, so there are no callbacks or property writes.
-- Work backwards to preserve dependencies between successive assignments.
compactCopies :: Array PhpExpr -> Array PhpExpr
compactCopies block = foldr step [] (map (mapBlocks compactCopies) block)
  where
  copy = case _ of
    PhpVar _ -> true
    PhpPropertyAccess e _ -> copy e
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    _ -> false
  step stmt rest = case stmt, Array.uncons rest of
    PhpAssign name value, Just { head: PhpReturn e, tail }
      | copy value && Array.length (Array.filter (eq name) (readNames e)) == 1 ->
          [ PhpReturn (mapLocals (\v -> if v == name then value else PhpVar v) identity e) ] <> tail
    _, _ -> [ stmt ] <> rest

