-- | Sub-pass A of `TcoRecordOpt`: nested/flat record literal scalarization for
-- | non-escaping TCO loop accumulators. Unboxes leaf paths before the loop,
-- | updates scalar locals per iteration, and reconstructs the object on exit.
module Phpurs.PhpPass.TcoRecordOpt.Scalarize
  ( tryScalarizeParam
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children, mapChildren)
import Phpurs.PhpPass.TcoRecordOpt.Support
  ( TailJumpSlice
  , collectReturnVars
  , containsGoto
  , mentionsAnyVar
  , parseTailJumpAt
  , traverseMaybe
  )

data RecShape
  = RecLeaf
  | RecObj (Array { key :: String, shape :: RecShape })

derive instance eqRecShape :: Eq RecShape

type ScalarizeCtx =
  { label :: String
  , param :: String
  , shape :: RecShape
  , pathToVar :: Map (Array String) String
  , scalarVars :: Array String
  , dirtyVar :: String
  , reconstructed :: PhpExpr
  , retVars :: Set String
  }

extractRecShape :: PhpExpr -> Maybe RecShape
extractRecShape = case _ of
  PhpAssocArray fields | not (A.null fields) ->
    Just (RecObj (map (\f -> { key: f.key, shape: go f.value }) fields))
  _ -> Nothing
  where
  go = case _ of
    PhpAssocArray fields | not (A.null fields) ->
      RecObj (map (\f -> { key: f.key, shape: go f.value }) fields)
    _ -> RecLeaf

shapeLeafPaths :: RecShape -> Array (Array String)
shapeLeafPaths = go []
  where
  go prefix = case _ of
    RecLeaf -> [ prefix ]
    RecObj fields -> A.concatMap (\f -> go (A.snoc prefix f.key) f.shape) fields

extractLeafExprs :: RecShape -> PhpExpr -> Maybe (Array PhpExpr)
extractLeafExprs shape expr = case shape, expr of
  RecLeaf, e -> Just [ e ]
  RecObj sFields, PhpAssocArray eFields
    | A.length sFields == A.length eFields ->
        go (A.zip sFields eFields) []
  _, _ -> Nothing
  where
  go pairs acc = case A.uncons pairs of
    Nothing -> Just acc
    Just { head: Tuple sf ef, tail }
      | sf.key == ef.key -> case extractLeafExprs sf.shape ef.value of
          Just xs -> go tail (acc <> xs)
          Nothing -> Nothing
      | otherwise -> Nothing

rebuildAssocTree :: RecShape -> Array String -> PhpExpr
rebuildAssocTree shape vars = (go shape 0).expr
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

buildAccessChain :: PhpExpr -> Array String -> PhpExpr
buildAccessChain = foldl PhpPropertyAccess

extractAccessPath :: String -> PhpExpr -> Maybe (Array String)
extractAccessPath target = go
  where
  go = case _ of
    PhpVar v | v == target -> Just []
    PhpPropertyAccess inner k -> (\p -> A.snoc p k) <$> go inner
    PhpRecordAccess inner k -> (\p -> A.snoc p k) <$> go inner
    _ -> Nothing

tryScalarizeParam :: String -> String -> Array PhpExpr -> Maybe (Array PhpExpr)
tryScalarizeParam label param body = do
  -- Split off everything before `PhpLabel label` (in case a prior param added prologue stmts)
  labelIdx <- A.findIndex (\s -> s == PhpLabel label) body
  let preLabel = A.take labelIdx body
  let loopBody = A.drop (labelIdx + 1) body
  -- Collect all tail jumps updating `param`
  jumps <- collectTailUpdates label param loopBody
  -- Require at least one record-literal update and identical shape across all of them.
  shape <- unifyShapes jumps
  let leafPaths = shapeLeafPaths shape
  if A.null leafPaths || A.length leafPaths > 16 then Nothing
  else do
    let leafPathSet = Set.fromFoldable leafPaths
    let retVars = collectReturnVars loopBody
    -- Verify `param` never escapes anywhere in `loopBody` (outside tail-jump assigns).
    if not (checkScalarizeSafe label param leafPathSet retVars loopBody) then Nothing
    else
      let
        scalarVars = A.mapWithIndex (\i _ -> "__sr_" <> param <> "_" <> show i) leafPaths
        dirtyVar = "__sr_" <> param <> "_dirty"
        initStmts =
          A.zipWith (\v path -> PhpAssign v (buildAccessChain (PhpVar param) path)) scalarVars
            leafPaths
            <> [ PhpAssign dirtyVar (PhpBoolean false) ]
        ctx =
          { label
          , param
          , shape
          , pathToVar: Map.fromFoldable (A.zip leafPaths scalarVars)
          , scalarVars
          , dirtyVar
          , reconstructed: PhpTernary (PhpVar dirtyVar) (rebuildAssocTree shape scalarVars)
              (PhpVar param)
          , retVars
          }
      in
        Just (preLabel <> initStmts <> [ PhpLabel label ] <> rewriteScalarizeBlock ctx loopBody)

collectTailUpdates :: String -> String -> Array PhpExpr -> Maybe (Array (Maybe RecShape))
collectTailUpdates label param = goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      let
        prefRes = A.concat <$> traverseMaybe goStmt slice.prefix
        suffRes = A.concat <$> traverseMaybe goStmt slice.suffix
        updateShape = case A.find (\a -> a.param == param) slice.assigns of
          Nothing -> Just Nothing
          Just a -> case A.find (\s -> s.tmp == a.tmp) slice.saves of
            Nothing -> Nothing
            Just s -> case s.rhs of
              PhpVar v | v == param -> Just Nothing
              other -> Just <$> extractRecShape other
      in
        case prefRes, updateShape, suffRes of
          Just ps, Just us, Just ss -> Just (ps <> [ us ] <> ss)
          _, _, _ -> Nothing
    Nothing ->
      if any (containsGoto label) stmts then A.concat <$> traverseMaybe goStmt stmts
      else Just []

  goStmt = case _ of
    PhpIf _ t e -> do
      ts <- goBlock t
      es <- goBlock e
      pure (ts <> es)
    PhpWhile _ b -> goBlock b
    PhpSwitch _ cs md -> do
      css <- A.concat <$> traverseMaybe (\c -> goBlock c.stmts) cs
      mds <- case md of
        Just d -> goBlock d
        Nothing -> pure []
      pure (css <> mds)
    PhpGoto l | l == label -> Nothing
    _ -> Just []

unifyShapes :: Array (Maybe RecShape) -> Maybe RecShape
unifyShapes arr = case A.uncons (A.catMaybes arr) of
  Nothing -> Nothing
  Just { head, tail } -> if all (_ == head) tail then Just head else Nothing

checkScalarizeSafe
  :: String -> String -> Set (Array String) -> Set String -> Array PhpExpr -> Boolean
checkScalarizeSafe label param leafPaths retVars = goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      all goStmt slice.prefix && all (\s -> goExpr s.rhs) slice.saves && all goStmt slice.suffix
    Nothing -> all goStmt stmts

  goStmt = case _ of
    PhpReturn (PhpVar v) | v == param -> true
    PhpAssign dst (PhpVar v) | v == param -> Set.member dst retVars
    PhpAssign v _ | v == param -> false
    PhpAssign _ rhs -> goExpr rhs
    PhpAssignExpr lhs rhs -> not (mentionsAnyVar param lhs) && goExpr rhs
    PhpIf c t e -> goExpr c && goBlock t && goBlock e
    PhpWhile c b -> goExpr c && goBlock b
    PhpSwitch s cs md ->
      goExpr s
        && all (\c -> all goExpr c.matchCases && goBlock c.stmts) cs
        && case md of
          Just d -> goBlock d
          Nothing -> true
    PhpReturn e -> goExpr e
    PhpThrow e -> goExpr e
    other -> goExpr other

  goExpr expr = case extractAccessPath param expr of
    Just path -> Set.member path leafPaths
    Nothing -> case expr of
      PhpVar v -> v /= param
      PhpFunction caps _ _ body ->
        not (any (\c -> c == param || c == ("&" <> param)) caps) && all goExpr body
      PhpCompactFunction caps _ _ body ->
        not (any (\c -> c == param || c == ("&" <> param)) caps) && all goExpr body
      other -> all goExpr (children other)

rewriteScalarizeBlock :: ScalarizeCtx -> Array PhpExpr -> Array PhpExpr
rewriteScalarizeBlock ctx stmts = case parseTailJumpAt ctx.label stmts of
  Just slice ->
    map (rewriteScalarizeStmt ctx) slice.prefix
      <> rewriteScalarizeJump ctx slice
      <> map (rewriteScalarizeStmt ctx) slice.suffix
  Nothing -> map (rewriteScalarizeStmt ctx) stmts

rewriteScalarizeJump :: ScalarizeCtx -> TailJumpSlice -> Array PhpExpr
rewriteScalarizeJump ctx slice = case A.find (\a -> a.param == ctx.param) slice.assigns of
  Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
    Just sv | Just leafExprs <- extractLeafExprs ctx.shape sv.rhs ->
      let
        otherSaves = A.filter (\s -> s.tmp /= pa.tmp) slice.saves
        otherAssigns = A.filter (\a -> a.param /= ctx.param) slice.assigns
        leafTmps = A.mapWithIndex (\i _ -> "__srt_" <> pa.tmp <> "_" <> show i) leafExprs
        leafSaveStmts = A.zipWith (\t e -> PhpAssign t (rewriteScalarizeExpr ctx e)) leafTmps
          leafExprs
        otherSaveStmts = map (\s -> PhpAssign s.tmp (rewriteScalarizeExpr ctx s.rhs)) otherSaves
        otherAssignStmts = map (\a -> PhpAssign a.param (PhpVar a.tmp)) otherAssigns
        leafAssignStmts = A.zipWith (\v t -> PhpAssign v (PhpVar t)) ctx.scalarVars leafTmps
      in
        otherSaveStmts <> leafSaveStmts <> otherAssignStmts <> leafAssignStmts
          <> [ PhpAssign ctx.dirtyVar (PhpBoolean true), PhpGoto ctx.label ]
    _ -> keepJump
  Nothing -> keepJump
  where
  -- Unchanged self-assign or non-literal (already verified unchanged)
  keepJump =
    map (\s -> PhpAssign s.tmp (rewriteScalarizeExpr ctx s.rhs)) slice.saves
      <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) slice.assigns
      <> [ PhpGoto ctx.label ]

rewriteScalarizeStmt :: ScalarizeCtx -> PhpExpr -> PhpExpr
rewriteScalarizeStmt ctx = case _ of
  PhpReturn (PhpVar v) | v == ctx.param -> PhpReturn ctx.reconstructed
  PhpAssign dst (PhpVar v) | v == ctx.param && Set.member dst ctx.retVars ->
    PhpAssign dst ctx.reconstructed
  PhpIf c t e ->
    PhpIf (rewriteScalarizeExpr ctx c) (rewriteScalarizeBlock ctx t) (rewriteScalarizeBlock ctx e)
  PhpWhile c b -> PhpWhile (rewriteScalarizeExpr ctx c) (rewriteScalarizeBlock ctx b)
  PhpSwitch s cs md ->
    PhpSwitch (rewriteScalarizeExpr ctx s)
      ( map
          ( \c ->
              { matchCases: map (rewriteScalarizeExpr ctx) c.matchCases
              , stmts: rewriteScalarizeBlock ctx c.stmts
              }
          )
          cs
      )
      (map (rewriteScalarizeBlock ctx) md)
  PhpAssign v rhs -> PhpAssign v (rewriteScalarizeExpr ctx rhs)
  PhpAssignExpr lhs rhs ->
    PhpAssignExpr (rewriteScalarizeExpr ctx lhs) (rewriteScalarizeExpr ctx rhs)
  PhpReturn e -> PhpReturn (rewriteScalarizeExpr ctx e)
  PhpThrow e -> PhpThrow (rewriteScalarizeExpr ctx e)
  other -> rewriteScalarizeExpr ctx other

rewriteScalarizeExpr :: ScalarizeCtx -> PhpExpr -> PhpExpr
rewriteScalarizeExpr ctx expr = case extractAccessPath ctx.param expr of
  Just path | Just sv <- Map.lookup path ctx.pathToVar -> PhpVar sv
  _ -> case expr of
    PhpFunction caps args ret body -> PhpFunction caps args ret body
    PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret body
    other -> mapChildren (rewriteScalarizeExpr ctx) other
