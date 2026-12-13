-- | Recursive shape representation for `TcoRecordOpt.Scalarize`, covering both
-- | record literals (`PhpAssocArray`) and PureScript positional product
-- | constructors (`PhpNew cls args` with `value0`, `value1`, ... fields).
module Phpurs.PhpPass.TcoRecordOpt.ScalarizeShape
  ( RecShape(..)
  , buildAccessChain
  , extractAccessPathEnv
  , extractLeafExprs
  , extractRecShape
  , rebuildTree
  , shapeLeafPaths
  , shapePrefixPaths
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))

data RecShape
  = RecLeaf
  | RecObj (Array { key :: String, shape :: RecShape })
  | RecCtor String (Array RecShape)

derive instance eqRecShape :: Eq RecShape

-- | PureScript positional ADT constructors always store fields in `value0`,
-- | `value1`, ...; exclude non-ADT runtime helper classes.
isScalarizableCtor :: String -> Boolean
isScalarizableCtor cls =
  cls /= "\\Data\\Lazy\\Phpurs_Lazy" && cls /= "\\Exception" && cls /= "\\stdClass"

extractRecShape :: PhpExpr -> Maybe RecShape
extractRecShape = case _ of
  PhpAssocArray fields | not (A.null fields) ->
    Just (RecObj (map (\f -> { key: f.key, shape: go f.value }) fields))
  PhpNew cls args | isScalarizableCtor cls && not (A.null args) ->
    Just (RecCtor cls (map go args))
  _ -> Nothing
  where
  go = case _ of
    PhpAssocArray fields | not (A.null fields) ->
      RecObj (map (\f -> { key: f.key, shape: go f.value }) fields)
    PhpNew cls args | isScalarizableCtor cls && not (A.null args) ->
      RecCtor cls (map go args)
    _ -> RecLeaf

shapeLeafPaths :: RecShape -> Array (Array String)
shapeLeafPaths = go []
  where
  go prefix = case _ of
    RecLeaf -> [ prefix ]
    RecObj fields -> A.concatMap (\f -> go (A.snoc prefix f.key) f.shape) fields
    RecCtor _ args ->
      A.concat (A.mapWithIndex (\i s -> go (A.snoc prefix ("value" <> show i)) s) args)

-- | All strict non-empty prefixes of leaf paths (intermediate sub-records /
-- | sub-constructors that may be bound to local aliases during destructuring).
shapePrefixPaths :: RecShape -> Set (Array String)
shapePrefixPaths shape =
  foldl addPrefixes Set.empty (shapeLeafPaths shape)
  where
  addPrefixes acc path =
    let
      n = A.length path
    in
      if n <= 1 then acc
      else foldl (\s i -> Set.insert (A.take i path) s) acc (A.range 1 (n - 1))

extractLeafExprs :: RecShape -> PhpExpr -> Maybe (Array PhpExpr)
extractLeafExprs shape expr = case shape, expr of
  RecLeaf, e -> Just [ e ]
  RecObj sFields, PhpAssocArray eFields
    | A.length sFields == A.length eFields ->
        goObj (A.zip sFields eFields) []
  RecCtor sCls sArgs, PhpNew eCls eArgs
    | sCls == eCls && A.length sArgs == A.length eArgs ->
        goCtor (A.zip sArgs eArgs) []
  _, _ -> Nothing
  where
  goObj pairs acc = case A.uncons pairs of
    Nothing -> Just acc
    Just { head: Tuple sf ef, tail }
      | sf.key == ef.key -> case extractLeafExprs sf.shape ef.value of
          Just xs -> goObj tail (acc <> xs)
          Nothing -> Nothing
      | otherwise -> Nothing
  goCtor pairs acc = case A.uncons pairs of
    Nothing -> Just acc
    Just { head: Tuple sa ea, tail } -> case extractLeafExprs sa ea of
      Just xs -> goCtor tail (acc <> xs)
      Nothing -> Nothing

rebuildTree :: RecShape -> Array String -> PhpExpr
rebuildTree shape vars = (go shape 0).expr
  where
  go RecLeaf idx = case A.index vars idx of
    Just v -> { expr: PhpVar v, next: idx + 1 }
    Nothing -> { expr: PhpNull, next: idx + 1 }
  go (RecObj fields) idx =
    let
      res = foldl
        ( \acc f ->
            let
              r = go f.shape acc.next
            in
              { items: A.snoc acc.items { key: f.key, value: r.expr }, next: r.next }
        )
        { items: [], next: idx }
        fields
    in
      { expr: PhpAssocArray res.items, next: res.next }
  go (RecCtor cls args) idx =
    let
      res = foldl
        ( \acc s ->
            let
              r = go s acc.next
            in
              { items: A.snoc acc.items r.expr, next: r.next }
        )
        { items: [], next: idx }
        args
    in
      { expr: PhpNew cls res.items, next: res.next }

buildAccessChain :: PhpExpr -> Array String -> PhpExpr
buildAccessChain = foldl PhpPropertyAccess

extractAccessPathEnv :: Map String (Array String) -> PhpExpr -> Maybe (Array String)
extractAccessPathEnv pathEnv = go
  where
  go = case _ of
    PhpVar v -> Map.lookup v pathEnv
    PhpPropertyAccess inner k -> (\p -> A.snoc p k) <$> go inner
    PhpRecordAccess inner k -> (\p -> A.snoc p k) <$> go inner
    _ -> Nothing
