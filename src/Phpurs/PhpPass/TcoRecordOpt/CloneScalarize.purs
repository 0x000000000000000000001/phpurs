-- | Sub-pass B0 of `TcoRecordOpt`: clone-chain record scalarization for
-- | non-escaping TCO loop accumulators. Handles single, multi-branch rollback,
-- | and chained `clone` updates (`$v = clone $p; $v->k = ...; $w = clone $v`)
-- | by keeping all accessed fields in scalar locals across loop iterations and
-- | materializing `clone $param` with updated fields once on loop exit.
module Phpurs.PhpPass.TcoRecordOpt.CloneScalarize
  ( tryCloneScalarizeParam
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars, containsGoto, mentionsVar, stripRef)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.TcoRecordOpt.Support
  ( TailJumpSlice
  , allocFreshOrDefault
  , collectReturnVars
  , countVarAssignsBlock
  , countVarRefsBlock
  , matchCloneStep
  , parseTailJumpAt
  )

type AnalysisRes = { fields :: Set String, updates :: Int }

type ScopeCtx =
  { label :: String
  , param :: String
  , retVars :: Set String
  , totalRefs :: Map String Int
  , totalAssigns :: Map String Int
  }

type RewriteCtx =
  { scope :: ScopeCtx
  , fields :: Array String
  , paramFieldVars :: Map String String
  , dirtyVar :: String
  }

type Env = Map String (Map String String)

tryCloneScalarizeParam :: String -> String -> Array PhpExpr -> Maybe (Array PhpExpr)
tryCloneScalarizeParam label param body = do
  labelIdx <- A.findIndex (\s -> s == PhpLabel label) body
  let preLabel = A.take labelIdx body
  let loopBody = A.drop (labelIdx + 1) body
  let
    scope =
      { label
      , param
      , retVars: collectReturnVars loopBody
      , totalRefs: countVarRefsBlock body
      , totalAssigns: countVarAssignsBlock body
      }
  res <- analyzeBlock scope (Set.singleton param) loopBody
  let fields = A.fromFoldable res.fields
  if res.updates <= 0 || A.null fields || A.length fields > Budget.scalarizeMaxLeafPaths then
    Nothing
  else
    let
      used0 = allMentionedVars body
      alloc = allocFieldVars used0 param fields
      dirtyVar = allocFreshOrDefault alloc.used ("__cs_" <> param <> "_dirty")
      initStmts =
        A.zipWith (\k v -> PhpAssign v (PhpPropertyAccess (PhpVar param) k)) fields alloc.vars
          <> [ PhpAssign dirtyVar (PhpBoolean false) ]
      paramFieldVars = Map.fromFoldable (A.zip fields alloc.vars)
      rctx = { scope, fields, paramFieldVars, dirtyVar }
      env0 = Map.singleton param paramFieldVars
      rewritten = rewriteBlock rctx (Set.insert dirtyVar alloc.used) env0 loopBody
    in
      Just (preLabel <> initStmts <> [ PhpLabel label ] <> rewritten.stmts)

allocFieldVars
  :: Set String -> String -> Array String -> { vars :: Array String, used :: Set String }
allocFieldVars used0 prefix fields =
  foldl step { vars: [], used: used0 } fields
  where
  step acc k =
    let
      v = allocFreshOrDefault acc.used ("__cs_" <> prefix <> "_" <> k)
    in
      { vars: A.snoc acc.vars v, used: Set.insert v acc.used }

isScopeContained :: ScopeCtx -> String -> Array PhpExpr -> Boolean
isScopeContained ctx v scopeStmts =
  Map.lookup v ctx.totalAssigns == Just 1
    && Map.lookup v ctx.totalRefs == Map.lookup v (countVarRefsBlock scopeStmts)

analyzeBlock :: ScopeCtx -> Set String -> Array PhpExpr -> Maybe AnalysisRes
analyzeBlock ctx derived stmts = case parseTailJumpAt ctx.label stmts of
  Just slice -> do
    let saveStmts = map (\s -> PhpAssign s.tmp s.rhs) slice.saves
    rPref <- analyzeSeq ctx saveStmts derived slice.prefix
    rJump <- analyzeTailJump ctx rPref.derived slice
    rSuff <- analyzeBlock ctx derived slice.suffix
    pure (mergeRes (mergeRes rPref.res rJump) rSuff)
  Nothing -> _.res <$> analyzeSeq ctx [] derived stmts

analyzeSeq
  :: ScopeCtx
  -> Array PhpExpr
  -> Set String
  -> Array PhpExpr
  -> Maybe { res :: AnalysisRes, derived :: Set String }
analyzeSeq ctx tailScope = go { fields: Set.empty, updates: 0 }
  where
  go acc derived stmts
    | Just step <- matchCloneStep derived stmts
    , isScopeContained ctx step.objVar (stmts <> tailScope) = do
        rhsFields <- foldExprFields ctx derived (map _.rhs step.writes)
        let writeFields = Set.fromFoldable (map _.key step.writes)
        let acc' = acc { fields = Set.unions [ acc.fields, rhsFields, writeFields ] }
        go acc' (Set.insert step.objVar derived) step.rest
    | Just { head, tail } <- A.uncons stmts = case head of
        PhpAssign v (PhpVar parent)
          | Set.member parent derived
          , not (Set.member v derived)
          , not (Set.member v ctx.retVars)
          , isScopeContained ctx v (stmts <> tailScope) ->
              go acc (Set.insert v derived) tail
        _ -> do
          rHead <- analyzeStmt ctx derived head
          go (mergeRes acc rHead) derived tail
    | otherwise = Just { res: acc, derived }

analyzeTailJump :: ScopeCtx -> Set String -> TailJumpSlice -> Maybe AnalysisRes
analyzeTailJump ctx derived slice = case A.find (\a -> a.param == ctx.param) slice.assigns of
  Nothing -> do
    fs <- foldExprFields ctx derived (map _.rhs slice.saves)
    pure { fields: fs, updates: 0 }
  Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
    Nothing -> Nothing
    Just sv -> case sv.rhs of
      PhpVar v | Set.member v derived -> do
        let otherSaves = A.filter (\s -> s.tmp /= pa.tmp) slice.saves
        fs <- foldExprFields ctx derived (map _.rhs otherSaves)
        pure { fields: fs, updates: if v == ctx.param then 0 else 1 }
      _ -> Nothing

analyzeStmt :: ScopeCtx -> Set String -> PhpExpr -> Maybe AnalysisRes
analyzeStmt ctx derived = case _ of
  PhpReturn expr -> (\fs -> { fields: fs, updates: 0 }) <$> analyzeExprWith true ctx derived expr
  PhpAssign dst expr | Set.member dst ctx.retVars ->
    (\fs -> { fields: fs, updates: 0 }) <$> analyzeExprWith true ctx derived expr
  PhpAssign v _ | Set.member v derived -> Nothing
  PhpAssign _ rhs -> (\fs -> { fields: fs, updates: 0 }) <$> analyzeExprWith false ctx derived rhs
  PhpAssignExpr lhs rhs
    | any (\v -> mentionsVar v lhs) derived -> Nothing
    | otherwise -> (\fs -> { fields: fs, updates: 0 }) <$> analyzeExprWith false ctx derived rhs
  PhpUnset v | Set.member v derived -> Nothing
  PhpIf c t e -> do
    fc <- analyzeExprWith false ctx derived c
    rt <- analyzeBlock ctx derived t
    re <- analyzeBlock ctx derived e
    pure (mergeRes { fields: fc, updates: 0 } (mergeRes rt re))
  PhpWhile c b ->
    if any (containsGoto ctx.label) b then Nothing
    else do
      fc <- analyzeExprWith false ctx derived c
      rb <- analyzeBlock ctx derived b
      pure (mergeRes { fields: fc, updates: 0 } rb)
  PhpSwitch s cs md -> do
    fs <- analyzeExprWith false ctx derived s
    rCases <- traverse (analyzeCase ctx derived) cs
    rDef <- case md of
      Just d -> analyzeBlock ctx derived d
      Nothing -> pure { fields: Set.empty, updates: 0 }
    pure (foldl mergeRes (mergeRes { fields: fs, updates: 0 } rDef) rCases)
  PhpGoto l | l == ctx.label -> Nothing
  PhpThrow expr -> (\fs -> { fields: fs, updates: 0 }) <$> analyzeExprWith false ctx derived expr
  other -> (\fs -> { fields: fs, updates: 0 }) <$> analyzeExprWith false ctx derived other

analyzeCase
  :: ScopeCtx
  -> Set String
  -> { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe AnalysisRes
analyzeCase ctx derived c = do
  fm <- foldExprFields ctx derived c.matchCases
  rs <- analyzeBlock ctx derived c.stmts
  pure (mergeRes { fields: fm, updates: 0 } rs)

analyzeExprWith :: Boolean -> ScopeCtx -> Set String -> PhpExpr -> Maybe (Set String)
analyzeExprWith allowParam ctx derived = go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) k | Set.member v derived -> Just (Set.singleton k)
    PhpRecordAccess (PhpVar v) k | Set.member v derived -> Just (Set.singleton k)
    PhpVar v
      | allowParam && v == ctx.param -> Just Set.empty
      | Set.member v derived -> Nothing
      | otherwise -> Just Set.empty
    PhpUnset v | Set.member v derived -> Nothing
    PhpRaw s | any (\v -> String.contains (Pattern ("$" <> safeName v)) s) derived -> Nothing
    PhpFunction caps _ _ _ | any (\c -> Set.member (stripRef c) derived) caps -> Nothing
    PhpCompactFunction caps _ _ _ | any (\c -> Set.member (stripRef c) derived) caps -> Nothing
    other -> foldl (\acc m -> Set.union <$> acc <*> m) (Just Set.empty)
      (map go (localChildren other))

foldExprFields :: ScopeCtx -> Set String -> Array PhpExpr -> Maybe (Set String)
foldExprFields ctx derived =
  foldl (\acc e -> Set.union <$> acc <*> analyzeExprWith false ctx derived e) (Just Set.empty)

mergeRes :: AnalysisRes -> AnalysisRes -> AnalysisRes
mergeRes a b = { fields: Set.union a.fields b.fields, updates: a.updates + b.updates }

rewriteBlock
  :: RewriteCtx
  -> Set String
  -> Env
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, used :: Set String }
rewriteBlock ctx used0 env stmts = case parseTailJumpAt ctx.scope.label stmts of
  Just slice ->
    let
      saveStmts = map (\s -> PhpAssign s.tmp s.rhs) slice.saves
      pref = rewriteSeq ctx saveStmts used0 env slice.prefix
      jumpStmts = rewriteTailJump ctx pref.env slice
      suff = rewriteBlock ctx pref.used env slice.suffix
    in
      { stmts: pref.stmts <> jumpStmts <> suff.stmts, used: suff.used }
  Nothing ->
    let
      res = rewriteSeq ctx [] used0 env stmts
    in
      { stmts: res.stmts, used: res.used }

rewriteSeq
  :: RewriteCtx
  -> Array PhpExpr
  -> Set String
  -> Env
  -> Array PhpExpr
  -> { stmts :: Array PhpExpr, used :: Set String, env :: Env }
rewriteSeq ctx tailScope used0 env0 = go [] used0 env0
  where
  go acc used env stmts
    | Just step <- matchCloneStep (Map.keys env) stmts
    , isScopeContained ctx.scope step.objVar (stmts <> tailScope)
    , Just parentMap <- Map.lookup step.parent env =
        let
          writtenKeys = map _.key step.writes
          alloc = allocFieldVars used step.objVar writtenKeys
          writeStmts = A.zipWith (\v w -> PhpAssign v (rewriteExpr env w.rhs)) alloc.vars
            step.writes
          objMap = foldl (\m (Tuple k v) -> Map.insert k v m) parentMap
            (A.zip writtenKeys alloc.vars)
        in
          go (acc <> writeStmts) alloc.used (Map.insert step.objVar objMap env) step.rest
    | Just { head, tail } <- A.uncons stmts = case head of
        PhpAssign v (PhpVar parent)
          | Just parentMap <- Map.lookup parent env
          , not (Map.member v env)
          , not (Set.member v ctx.scope.retVars)
          , isScopeContained ctx.scope v (stmts <> tailScope) ->
              go acc used (Map.insert v parentMap env) tail
        _ ->
          let
            rHead = rewriteStmt ctx used env head
          in
            go (acc <> rHead.stmts) rHead.used env tail
    | otherwise = { stmts: acc, used, env }

rewriteTailJump :: RewriteCtx -> Env -> TailJumpSlice -> Array PhpExpr
rewriteTailJump ctx env slice = case A.find (\a -> a.param == ctx.scope.param) slice.assigns of
  Just pa
    | Just sv <- A.find (\s -> s.tmp == pa.tmp) slice.saves
    , PhpVar v <- sv.rhs
    , Just vMap <- Map.lookup v env ->
        let
          otherSaves = A.filter (\s -> s.tmp /= pa.tmp) slice.saves
          otherAssigns = A.filter (\a -> a.param /= ctx.scope.param) slice.assigns
          otherSaveStmts = map (\s -> PhpAssign s.tmp (rewriteExpr env s.rhs)) otherSaves
          otherAssignStmts = map (\a -> PhpAssign a.param (PhpVar a.tmp)) otherAssigns
          fieldAssigns = A.mapMaybe
            ( \k -> do
                dst <- Map.lookup k ctx.paramFieldVars
                src <- Map.lookup k vMap
                if src == dst then Nothing else Just (PhpAssign dst (PhpVar src))
            )
            ctx.fields
          dirtyStmt =
            if A.null fieldAssigns then [] else [ PhpAssign ctx.dirtyVar (PhpBoolean true) ]
        in
          otherSaveStmts <> otherAssignStmts <> fieldAssigns <> dirtyStmt <>
            [ PhpGoto ctx.scope.label ]
  _ ->
    map (\s -> PhpAssign s.tmp (rewriteExpr env s.rhs)) slice.saves
      <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) slice.assigns
      <> [ PhpGoto ctx.scope.label ]

materializeParam :: RewriteCtx -> Array PhpExpr
materializeParam ctx =
  let
    writeBack = A.mapMaybe
      ( \k -> (\sv -> PhpAssignExpr (PhpPropertyAccess (PhpVar ctx.scope.param) k) (PhpVar sv)) <$>
          Map.lookup k ctx.paramFieldVars
      )
      ctx.fields
  in
    [ PhpIf (PhpVar ctx.dirtyVar)
        ([ PhpAssign ctx.scope.param (PhpClone (PhpVar ctx.scope.param)) ] <> writeBack)
        []
    ]

rewriteStmt
  :: RewriteCtx -> Set String -> Env -> PhpExpr -> { stmts :: Array PhpExpr, used :: Set String }
rewriteStmt ctx used env = case _ of
  PhpReturn expr -> emitExit PhpReturn expr
  PhpAssign dst expr | Set.member dst ctx.scope.retVars -> emitExit (PhpAssign dst) expr
  PhpIf c t e ->
    let
      rt = rewriteBlock ctx used env t
      re = rewriteBlock ctx rt.used env e
    in
      { stmts: [ PhpIf (rewriteExpr env c) rt.stmts re.stmts ], used: re.used }
  PhpWhile c b ->
    let
      rb = rewriteBlock ctx used env b
    in
      { stmts: [ PhpWhile (rewriteExpr env c) rb.stmts ], used: rb.used }
  PhpSwitch s cs md -> rewriteSwitch ctx used env s cs md
  other -> { stmts: [ rewriteExpr env other ], used }
  where
  emitExit mk expr =
    let
      expr' = rewriteExpr env expr
      mat = if mentionsVar ctx.scope.param expr' then materializeParam ctx else []
    in
      { stmts: mat <> [ mk expr' ], used }

rewriteSwitch
  :: RewriteCtx
  -> Set String
  -> Env
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> { stmts :: Array PhpExpr, used :: Set String }
rewriteSwitch ctx used env s cs md =
  let
    resCs = foldl
      ( \acc c ->
          let
            rc = rewriteBlock ctx acc.used env c.stmts
          in
            { cases: A.snoc acc.cases
                { matchCases: map (rewriteExpr env) c.matchCases, stmts: rc.stmts }
            , used: rc.used
            }
      )
      { cases: [], used }
      cs
    resDef = case md of
      Just d ->
        let
          rd = rewriteBlock ctx resCs.used env d
        in
          { def: Just rd.stmts, used: rd.used }
      Nothing -> { def: Nothing, used: resCs.used }
  in
    { stmts: [ PhpSwitch (rewriteExpr env s) resCs.cases resDef.def ], used: resDef.used }

rewriteExpr :: Env -> PhpExpr -> PhpExpr
rewriteExpr env = go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) k
      | Just fMap <- Map.lookup v env
      , Just sv <- Map.lookup k fMap -> PhpVar sv
    PhpRecordAccess (PhpVar v) k
      | Just fMap <- Map.lookup v env
      , Just sv <- Map.lookup k fMap -> PhpVar sv
    fn@(PhpFunction _ _ _ _) -> fn
    fn@(PhpCompactFunction _ _ _ _) -> fn
    other -> mapChildren go other
