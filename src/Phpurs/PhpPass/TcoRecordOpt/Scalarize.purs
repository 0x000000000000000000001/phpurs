-- | Sub-pass A of `TcoRecordOpt`: nested/flat record and product-constructor
-- | literal scalarization for non-escaping TCO loop accumulators. Unboxes leaf
-- | paths before the loop, tracks scope-contained intermediate prefix aliases,
-- | updates scalar locals per iteration (`__srt_*` staging temps later cleaned
-- | by `BranchClean.TcoTemps`), and reconstructs the object tree once on exit.
module Phpurs.PhpPass.TcoRecordOpt.Scalarize
  ( tryScalarizeParam
  , tryScalarizeParamWith
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars, containsGoto, mentionsVar, stripRef)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.TcoRecordOpt.ScalarizeShape
  ( RecShape
  , buildAccessChain
  , extractAccessPathEnv
  , extractLeafExprs
  , extractRecShape
  , rebuildTree
  , shapeLeafPaths
  , shapePrefixPaths
  )
import Phpurs.PhpPass.TcoRecordOpt.Support
  ( TailJumpSlice
  , allocFreshOrDefault
  , collectReturnVars
  , countVarAssignsBlock
  , countVarRefsBlock
  , parseTailJumpAt
  )

type PathEnv = Map String (Array String)

type CheckCtx =
  { label :: String
  , param :: String
  , leafPaths :: Set (Array String)
  , prefixPaths :: Set (Array String)
  , retVars :: Set String
  , totalRefs :: Map String Int
  , totalAssigns :: Map String Int
  }

type ScalarizeCtx =
  { label :: String
  , param :: String
  , shape :: RecShape
  , prefixPaths :: Set (Array String)
  , pathToVar :: Map (Array String) String
  , scalarVars :: Array String
  , dirtyVar :: String
  , reconstructed :: PhpExpr
  , retVars :: Set String
  , usedVars :: Set String
  , totalRefs :: Map String Int
  , totalAssigns :: Map String Int
  }

tryScalarizeParam :: String -> String -> Array PhpExpr -> Maybe (Array PhpExpr)
tryScalarizeParam = tryScalarizeParamWith Set.empty

tryScalarizeParamWith
  :: Set String -> String -> String -> Array PhpExpr -> Maybe (Array PhpExpr)
tryScalarizeParamWith extraExitVars label param body = do
  labelIdx <- A.findIndex (\s -> s == PhpLabel label) body
  let preLabel = A.take labelIdx body
  let loopBody = A.drop (labelIdx + 1) body
  jumps <- collectTailUpdates label param loopBody
  shape <- unifyShapes jumps
  let leafPaths = shapeLeafPaths shape
  if A.null leafPaths || A.length leafPaths > Budget.scalarizeMaxLeafPaths then Nothing
  else do
    let leafPathSet = Set.fromFoldable leafPaths
    let prefixPaths = shapePrefixPaths shape
    let retVars = Set.union extraExitVars (collectReturnVars loopBody)
    let totalRefs = countVarRefsBlock body
    let totalAssigns = countVarAssignsBlock body
    let
      cctx = { label, param, leafPaths: leafPathSet, prefixPaths, retVars, totalRefs, totalAssigns }
    let env0 = Map.singleton param []
    if not (checkScalarizeSafe cctx env0 loopBody) then Nothing
    else
      let
        used0 = allMentionedVars body
        alloc = allocScalarVars used0 param leafPaths
        dirtyVar = allocFreshOrDefault alloc.used ("__sr_" <> param <> "_dirty")
        usedVars = Set.insert dirtyVar alloc.used
        initStmts =
          A.zipWith (\v path -> PhpAssign v (buildAccessChain (PhpVar param) path)) alloc.vars
            leafPaths
            <> [ PhpAssign dirtyVar (PhpBoolean false) ]
        ctx =
          { label
          , param
          , shape
          , prefixPaths
          , pathToVar: Map.fromFoldable (A.zip leafPaths alloc.vars)
          , scalarVars: alloc.vars
          , dirtyVar
          , reconstructed: PhpTernary (PhpVar dirtyVar) (rebuildTree shape alloc.vars)
              (PhpVar param)
          , retVars
          , usedVars
          , totalRefs
          , totalAssigns
          }
      in
        Just
          (preLabel <> initStmts <> [ PhpLabel label ] <> rewriteScalarizeBlock ctx env0 loopBody)

allocScalarVars
  :: Set String -> String -> Array (Array String) -> { vars :: Array String, used :: Set String }
allocScalarVars used0 param paths =
  foldl step { vars: [], used: used0, idx: 0 } paths
    # \r -> { vars: r.vars, used: r.used }
  where
  step acc _ =
    let
      v = allocFreshOrDefault acc.used ("__sr_" <> param <> "_" <> show acc.idx)
    in
      { vars: A.snoc acc.vars v, used: Set.insert v acc.used, idx: acc.idx + 1 }

collectTailUpdates :: String -> String -> Array PhpExpr -> Maybe (Array (Maybe RecShape))
collectTailUpdates label param = goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      let
        prefRes = A.concat <$> traverse goStmt slice.prefix
        suffRes = A.concat <$> traverse goStmt slice.suffix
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
      if any (containsGoto label) stmts then A.concat <$> traverse goStmt stmts
      else Just []

  goStmt = case _ of
    PhpIf _ t e -> do
      ts <- goBlock t
      es <- goBlock e
      pure (ts <> es)
    PhpWhile _ b -> goBlock b
    PhpSwitch _ cs md -> do
      css <- A.concat <$> traverse (\c -> goBlock c.stmts) cs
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

isAliasContained :: Map String Int -> Map String Int -> String -> Array PhpExpr -> Boolean
isAliasContained totalRefs totalAssigns v scopeStmts =
  Map.lookup v totalAssigns == Just 1
    && Map.lookup v totalRefs == Map.lookup v (countVarRefsBlock scopeStmts)

checkScalarizeSafe :: CheckCtx -> PathEnv -> Array PhpExpr -> Boolean
checkScalarizeSafe ctx env stmts = case parseTailJumpAt ctx.label stmts of
  Just slice ->
    let
      saveStmts = map (\s -> PhpAssign s.tmp s.rhs) slice.saves
    in
      case checkScalarizeSeq ctx env saveStmts slice.prefix of
        Nothing -> false
        Just envAfter ->
          all (\s -> checkSaveExpr envAfter slice.assigns s) slice.saves
            && checkScalarizeSafe ctx env slice.suffix
  Nothing -> case checkScalarizeSeq ctx env [] stmts of
    Just _ -> true
    Nothing -> false
  where
  checkSaveExpr envAfter assigns s =
    let
      isSelfParamSave = any (\a -> a.param == ctx.param && a.tmp == s.tmp) assigns
    in
      case s.rhs of
        PhpVar v | isSelfParamSave && v == ctx.param -> true
        _ -> checkScalarizeExpr ctx envAfter s.rhs

checkScalarizeSeq :: CheckCtx -> PathEnv -> Array PhpExpr -> Array PhpExpr -> Maybe PathEnv
checkScalarizeSeq ctx env tailScope stmts = case A.uncons stmts of
  Nothing -> Just env
  Just { head, tail } -> case head of
    PhpAssign v rhs
      | not (Map.member v env)
      , not (Set.member v ctx.retVars)
      , Just path <- extractAccessPathEnv env rhs
      , Set.member path ctx.prefixPaths
      , isAliasContained ctx.totalRefs ctx.totalAssigns v (stmts <> tailScope) ->
          checkScalarizeSeq ctx (Map.insert v path env) tailScope tail
    _ ->
      if checkScalarizeStmt ctx env head then checkScalarizeSeq ctx env tailScope tail
      else Nothing

checkScalarizeStmt :: CheckCtx -> PathEnv -> PhpExpr -> Boolean
checkScalarizeStmt ctx env = case _ of
  PhpReturn (PhpVar v) | v == ctx.param -> true
  PhpAssign dst (PhpVar v) | v == ctx.param -> Set.member dst ctx.retVars
  PhpAssign v _ | Map.member v env -> false
  PhpAssign _ rhs -> checkScalarizeExpr ctx env rhs
  PhpAssignExpr lhs rhs ->
    not (any (\v -> mentionsVar v lhs) (Map.keys env)) && checkScalarizeExpr ctx env rhs
  PhpUnset v -> not (Map.member v env)
  PhpIf c t e -> checkScalarizeExpr ctx env c && checkScalarizeSafe ctx env t && checkScalarizeSafe
    ctx
    env
    e
  PhpWhile c b -> checkScalarizeExpr ctx env c && checkScalarizeSafe ctx env b
  PhpSwitch s cs md ->
    checkScalarizeExpr ctx env s
      && all
        (\c -> all (checkScalarizeExpr ctx env) c.matchCases && checkScalarizeSafe ctx env c.stmts)
        cs
      && case md of
        Just d -> checkScalarizeSafe ctx env d
        Nothing -> true
  PhpReturn e -> checkScalarizeExpr ctx env e
  PhpThrow e -> checkScalarizeExpr ctx env e
  other -> checkScalarizeExpr ctx env other

checkScalarizeExpr :: CheckCtx -> PathEnv -> PhpExpr -> Boolean
checkScalarizeExpr ctx env expr = case extractAccessPathEnv env expr of
  Just path | Set.member path ctx.leafPaths -> true
  _ -> case expr of
    PhpVar v -> not (Map.member v env)
    PhpUnset v -> not (Map.member v env)
    PhpRaw s -> not (any (\v -> String.contains (Pattern ("$" <> safeName v)) s) (Map.keys env))
    PhpFunction caps _ _ _ -> not (any (\c -> Map.member (stripRef c) env) caps)
    PhpCompactFunction caps _ _ _ -> not (any (\c -> Map.member (stripRef c) env) caps)
    other -> all (checkScalarizeExpr ctx env) (localChildren other)

rewriteScalarizeBlock :: ScalarizeCtx -> PathEnv -> Array PhpExpr -> Array PhpExpr
rewriteScalarizeBlock ctx env stmts = case parseTailJumpAt ctx.label stmts of
  Just slice ->
    let
      saveStmts = map (\s -> PhpAssign s.tmp s.rhs) slice.saves
      pref = rewriteSeq ctx env saveStmts slice.prefix
    in
      pref.stmts
        <> rewriteScalarizeJump ctx pref.env slice
        <> rewriteScalarizeBlock ctx env slice.suffix
  Nothing -> (rewriteSeq ctx env [] stmts).stmts

rewriteSeq
  :: ScalarizeCtx
  -> PathEnv
  -> Array PhpExpr
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, env :: PathEnv }
rewriteSeq ctx env0 tailScope = go [] env0
  where
  go acc env stmts = case A.uncons stmts of
    Nothing -> { stmts: acc, env }
    Just { head, tail } -> case head of
      PhpAssign v rhs
        | not (Map.member v env)
        , not (Set.member v ctx.retVars)
        , Just path <- extractAccessPathEnv env rhs
        , Set.member path ctx.prefixPaths
        , isAliasContained ctx.totalRefs ctx.totalAssigns v (stmts <> tailScope) ->
            go acc (Map.insert v path env) tail
      _ -> go (A.snoc acc (rewriteScalarizeStmt ctx env head)) env tail

rewriteScalarizeJump :: ScalarizeCtx -> PathEnv -> TailJumpSlice -> Array PhpExpr
rewriteScalarizeJump ctx env slice = case A.find (\a -> a.param == ctx.param) slice.assigns of
  Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
    Just sv | Just leafExprs <- extractLeafExprs ctx.shape sv.rhs ->
      let
        otherSaves = A.filter (\s -> s.tmp /= pa.tmp) slice.saves
        otherAssigns = A.filter (\a -> a.param /= ctx.param) slice.assigns
        leafTmps = A.mapWithIndex
          (\i _ -> allocFreshOrDefault ctx.usedVars ("__srt_" <> pa.tmp <> "_" <> show i))
          leafExprs
        leafSaveStmts = A.zipWith (\t e -> PhpAssign t (rewriteScalarizeExpr ctx env e)) leafTmps
          leafExprs
        otherSaveStmts = map (\s -> PhpAssign s.tmp (rewriteScalarizeExpr ctx env s.rhs)) otherSaves
        otherAssignStmts = map (\a -> PhpAssign a.param (PhpVar a.tmp)) otherAssigns
        leafAssignStmts = A.zipWith (\v t -> PhpAssign v (PhpVar t)) ctx.scalarVars leafTmps
      in
        otherSaveStmts <> leafSaveStmts <> otherAssignStmts <> leafAssignStmts
          <> [ PhpAssign ctx.dirtyVar (PhpBoolean true), PhpGoto ctx.label ]
    Just sv | PhpVar v <- sv.rhs, v == ctx.param ->
      let
        otherSaves = A.filter (\s -> s.tmp /= pa.tmp) slice.saves
        otherAssigns = A.filter (\a -> a.param /= ctx.param) slice.assigns
      in
        map (\s -> PhpAssign s.tmp (rewriteScalarizeExpr ctx env s.rhs)) otherSaves
          <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) otherAssigns
          <> [ PhpGoto ctx.label ]
    _ -> keepJump
  Nothing -> keepJump
  where
  keepJump =
    map (\s -> PhpAssign s.tmp (rewriteScalarizeExpr ctx env s.rhs)) slice.saves
      <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) slice.assigns
      <> [ PhpGoto ctx.label ]

rewriteScalarizeStmt :: ScalarizeCtx -> PathEnv -> PhpExpr -> PhpExpr
rewriteScalarizeStmt ctx env = case _ of
  PhpReturn (PhpVar v) | v == ctx.param -> PhpReturn ctx.reconstructed
  PhpAssign dst (PhpVar v) | v == ctx.param && Set.member dst ctx.retVars ->
    PhpAssign dst ctx.reconstructed
  PhpIf c t e ->
    PhpIf (rewriteScalarizeExpr ctx env c)
      (rewriteScalarizeBlock ctx env t)
      (rewriteScalarizeBlock ctx env e)
  PhpWhile c b -> PhpWhile (rewriteScalarizeExpr ctx env c) (rewriteScalarizeBlock ctx env b)
  PhpSwitch s cs md ->
    PhpSwitch (rewriteScalarizeExpr ctx env s)
      ( map
          ( \c ->
              { matchCases: map (rewriteScalarizeExpr ctx env) c.matchCases
              , stmts: rewriteScalarizeBlock ctx env c.stmts
              }
          )
          cs
      )
      (map (rewriteScalarizeBlock ctx env) md)
  other -> rewriteScalarizeExpr ctx env other

rewriteScalarizeExpr :: ScalarizeCtx -> PathEnv -> PhpExpr -> PhpExpr
rewriteScalarizeExpr ctx env expr = case extractAccessPathEnv env expr of
  Just path | Just sv <- Map.lookup path ctx.pathToVar -> PhpVar sv
  _ -> case expr of
    fn@(PhpFunction _ _ _ _) -> fn
    fn@(PhpCompactFunction _ _ _ _) -> fn
    other -> mapChildren (rewriteScalarizeExpr ctx env) other
