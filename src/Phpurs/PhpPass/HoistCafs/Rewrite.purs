-- | Statement and expression rewriting for `HoistCafs`, traversing function
-- | bodies and top-level values to hoist eligible closed subexpressions.
module Phpurs.PhpPass.HoistCafs.Rewrite
  ( hoistBody
  , hoistNestedFunctions
  ) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Bifunctor (lmap)
import Data.Foldable (all, foldl)
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..), fst, snd)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (isTcoLoopLabel, stripRef)
import Phpurs.PhpAst.Traversal (localChildren)
import Phpurs.PhpPass.HoistCafs.Eligibility
  ( PurityEnv
  , collectImmutableLocals
  , hasLoop
  , isHoistable
  , selectPureLocalPrefix
  )
import Phpurs.PhpPass.HoistCafs.Slots
  ( HoistState
  , emitClosureHoist
  , emitLoopHoist
  , emitStaticHoist
  )

-- | Recurse into top-level values (e.g. records holding dictionary methods) to
-- | optimize value-taking closures (`length args > 0`) and 0-arg thunks with loops.
hoistNestedFunctions :: PurityEnv -> String -> PhpExpr -> State Int PhpExpr
hoistNestedFunctions purity nsPrefix = go
  where
  go = case _ of
    PhpFunction caps args ret body -> hoistNestedFn purity nsPrefix caps args ret body
    PhpIf cond yes no ->
      PhpIf <$> go cond <*> traverse go yes <*> traverse go no
    PhpSwitch subj cases mbDef -> hoistNestedSwitch go subj cases mbDef
    PhpWhile cond body -> PhpWhile <$> go cond <*> traverse go body
    PhpTryCatch tryBody errVar catchBody ->
      PhpTryCatch <$> traverse go tryBody <*> pure errVar <*> traverse go catchBody
    PhpAssign v e -> PhpAssign v <$> go e
    PhpAssignExpr lhs rhs -> PhpAssignExpr <$> go lhs <*> go rhs
    PhpReturn e -> PhpReturn <$> go e
    PhpThrow e -> PhpThrow <$> go e
    PhpCall fn args -> PhpCall <$> go fn <*> traverse go args
    PhpNamedCall name args -> PhpNamedCall name <$> traverse go args
    PhpDirectCall name args -> PhpDirectCall name <$> traverse go args
    PhpNew cls args -> PhpNew cls <$> traverse go args
    PhpArray xs -> PhpArray <$> traverse go xs
    PhpAssocArray ps ->
      PhpAssocArray <$> traverse (\p -> (\v -> p { value = v }) <$> go p.value) ps
    PhpPropertyAccess e p -> (\e' -> PhpPropertyAccess e' p) <$> go e
    PhpRecordAccess e p -> (\e' -> PhpRecordAccess e' p) <$> go e
    PhpArrayIndex a i -> PhpArrayIndex <$> go a <*> go i
    PhpBinOp op l r -> PhpBinOp op <$> go l <*> go r
    PhpUnaryOp op e -> PhpUnaryOp op <$> go e
    PhpInstanceOf e cls -> (\e' -> PhpInstanceOf e' cls) <$> go e
    PhpClone e -> PhpClone <$> go e
    PhpTernary c t e -> PhpTernary <$> go c <*> go t <*> go e
    PhpMatch s cs d ->
      PhpMatch <$> go s
        <*> traverse (\c -> { val: _, body: _ } <$> go c.val <*> go c.body) cs
        <*> go d
    other -> pure other

hoistNestedFn
  :: PurityEnv
  -> String
  -> Array String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> State Int PhpExpr
hoistNestedFn purity nsPrefix caps args ret body
  | A.length args > 0 = do
      -- Top-level closed closures inside a module-level `PhpGlobalAssign`
      -- are instantiated once at module load, so `static` inside them is
      -- per-process; closures with captures or inside functions use
      -- `inClosure = true` (`$GLOBALS` slots) since PHP binds `static` per
      -- closure instance.
      let
        inClos = not (A.null caps)
        excluded = Set.fromFoldable (map stripRef caps <> map _.name args)
      body' <- hoistBody purity nsPrefix excluded inClos (hasLoop body) body
      pure (PhpFunction caps args ret body')
  | hasLoop body = do
      let excluded = Set.fromFoldable (map stripRef caps <> map _.name args)
      body' <- hoistBody purity nsPrefix excluded true true body
      pure (PhpFunction caps args ret body')
  | otherwise = do
      body' <- traverse (hoistNestedFunctions purity nsPrefix) body
      pure (PhpFunction caps args ret body')

hoistNestedSwitch
  :: (PhpExpr -> State Int PhpExpr)
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> State Int PhpExpr
hoistNestedSwitch go subj cases mbDef = do
  subj' <- go subj
  cases' <- traverse
    (\c -> (\stmts' -> c { stmts = stmts' }) <$> traverse go c.stmts)
    cases
  mbDef' <- traverse (traverse go) mbDef
  pure (PhpSwitch subj' cases' mbDef')

-- | When `isLoop` is true, hoist pure closed subexpressions into per-call lazy
-- | local slots initialized before the TCO loop label (backed by module-global
-- | slots when inside a closure).
-- | When `isLoop` is false:
-- |   - directly inside a named top-level function (`inClosure == false`), use
-- |     lazy PHP `static` slots (once per process, zero `$GLOBALS` lookup);
-- |   - inside an anonymous closure (`inClosure == true`), use module-unique
-- |     `$GLOBALS['__phpurs_caf_<ns>_<id>']` slots, because PHP 8 allocates
-- |     separate `static` variable tables for each closure instance with `use`.
hoistBody
  :: PurityEnv
  -> String
  -> Set String
  -> Boolean
  -> Boolean
  -> Array PhpExpr
  -> State Int (Array PhpExpr)
hoistBody purity nsPrefix excluded inClosure isLoop stmts = do
  gid <- get
  let
    imm = if isLoop && inClosure then Set.empty else collectImmutableLocals excluded stmts
    activeLabels = if isLoop then collectActiveLoopLabels stmts else Set.empty
    Tuple rewritten st = runState (hoistStmts (isLoop && inClosure) stmts)
      { nsPrefix
      , purity
      , inClosure
      , nextId: 0
      , nextGlobalId: gid
      , loopInits: []
      , immutableLocals: imm
      , cafLocals: Set.empty
      , inLoop: false
      , activeLoopLabels: activeLabels
      }
  modify_ (\_ -> st.nextGlobalId)
  pure (if A.null st.loopInits then rewritten else st.loopInits <> rewritten)

collectActiveLoopLabels :: Array PhpExpr -> Set String
collectActiveLoopLabels = foldl go Set.empty
  where
  go acc = case _ of
    PhpGoto lbl | isTcoLoopLabel lbl -> Set.insert lbl acc
    other -> foldl go acc (localChildren other)

scopedStmts :: Boolean -> Array PhpExpr -> State HoistState (Array PhpExpr)
scopedStmts isLoop xs = do
  saved <- _.cafLocals <$> get
  res <- hoistStmts isLoop xs
  modify_ \s -> s { cafLocals = saved }
  pure res

isCafRef :: Set String -> PhpExpr -> Boolean
isCafRef cafLocals = case _ of
  PhpVar w -> isJust (String.stripPrefix (Pattern "__phpurs_caf_") w) || Set.member w cafLocals
  _ -> false

hoistStmts :: Boolean -> Array PhpExpr -> State HoistState (Array PhpExpr)
hoistStmts isLoop stmts = A.concat <$> traverse (hoistStmt isLoop) stmts

hoistStmt :: Boolean -> PhpExpr -> State HoistState (Array PhpExpr)
hoistStmt isLoop stmt = case stmt of
  PhpLabel lbl -> do
    modify_ \s -> s
      { cafLocals = Set.empty, inLoop = s.inLoop || Set.member lbl s.activeLoopLabels }
    pure [ stmt ]
  PhpIf cond yes no -> do
    effLoop <- effectiveLoop isLoop
    Tuple cond' pre <- hoistExpr effLoop cond
    yes' <- scopedStmts isLoop yes
    no' <- scopedStmts isLoop no
    pure (pre <> [ PhpIf cond' yes' no' ])
  PhpSwitch subj cases mbDef -> hoistSwitchStmt isLoop subj cases mbDef
  PhpWhile cond body -> do
    savedInLoop <- _.inLoop <$> get
    modify_ \s -> s { inLoop = true }
    Tuple cond' pre <- hoistExpr true cond
    body' <- scopedStmts true body
    modify_ \s -> s { inLoop = savedInLoop }
    pure (pre <> [ PhpWhile cond' body' ])
  PhpTryCatch tryBody errVar catchBody -> do
    tryBody' <- scopedStmts isLoop tryBody
    catchBody' <- scopedStmts isLoop catchBody
    pure [ PhpTryCatch tryBody' errVar catchBody' ]
  PhpAssign v e -> do
    effLoop <- effectiveLoop isLoop
    Tuple e' pre <- hoistExpr effLoop e
    when (not effLoop) do
      st <- get
      when (Set.member v st.immutableLocals && isCafRef st.cafLocals e') do
        modify_ \s -> s { cafLocals = Set.insert v s.cafLocals }
    pure (pre <> [ PhpAssign v e' ])
  PhpAssignExpr lhs rhs -> do
    effLoop <- effectiveLoop isLoop
    Tuple rhs' pre <- hoistExpr effLoop rhs
    pure (pre <> [ PhpAssignExpr lhs rhs' ])
  PhpReturn e -> do
    effLoop <- effectiveLoop isLoop
    Tuple e' pre <- hoistExpr effLoop e
    pure (pre <> [ PhpReturn e' ])
  PhpThrow e -> do
    effLoop <- effectiveLoop isLoop
    Tuple e' pre <- hoistExpr effLoop e
    pure (pre <> [ PhpThrow e' ])
  other -> do
    effLoop <- effectiveLoop isLoop
    Tuple other' pre <- hoistExpr effLoop other
    pure (pre <> [ other' ])

effectiveLoop :: Boolean -> State HoistState Boolean
effectiveLoop isLoop = do
  st <- get
  pure (isLoop || st.inLoop)

hoistSwitchStmt
  :: Boolean
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> State HoistState (Array PhpExpr)
hoistSwitchStmt isLoop subj cases mbDef = do
  effLoop <- effectiveLoop isLoop
  Tuple subj' pre <- hoistExpr effLoop subj
  cases' <- traverse
    (\c -> (\stmts' -> c { stmts = stmts' }) <$> scopedStmts isLoop c.stmts)
    cases
  mbDef' <- traverse (scopedStmts isLoop) mbDef
  pure (pre <> [ PhpSwitch subj' cases' mbDef' ])

hoistExpr :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistExpr isLoop expr = do
  st <- get
  if isHoistable st.purity isLoop st.cafLocals expr then hoistCandidate isLoop expr
  else hoistSubExpr isLoop expr

hoistCandidate :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistCandidate isLoop expr = do
  st <- get
  let
    idx = st.nextId
    varName = (if isLoop then "__phpurs_licm_" else "__phpurs_caf_") <> show idx
    flagName = varName <> "_init"
    Tuple expr' gidAfterNested = runState
      (hoistNestedFunctions st.purity st.nsPrefix expr)
      st.nextGlobalId
  if isLoop then emitLoopHoist st idx varName flagName expr' gidAfterNested
  else if st.inClosure then emitClosureHoist st idx varName expr' gidAfterNested
  else emitStaticHoist idx varName flagName expr' gidAfterNested

hoistSubExpr :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistSubExpr isLoop expr = case expr of
  PhpFunction caps args ret body -> hoistClosureExpr caps args ret body
  PhpCompactFunction caps args ret body -> pure (Tuple (PhpCompactFunction caps args ret body) [])
  PhpCall _ _ -> hoistCallChain isLoop expr
  PhpNamedCall name args -> lmap (PhpNamedCall name) <$> hoistExprArray isLoop args
  PhpDirectCall name args -> lmap (PhpDirectCall name) <$> hoistExprArray isLoop args
  PhpNew cls args -> lmap (PhpNew cls) <$> hoistExprArray isLoop args
  PhpArray args -> lmap PhpArray <$> hoistExprArray isLoop args
  PhpAssocArray props -> lmap PhpAssocArray <$> hoistProps isLoop props
  PhpPropertyAccess e p -> lmap (\e' -> PhpPropertyAccess e' p) <$> hoistExpr isLoop e
  PhpRecordAccess e p -> lmap (\e' -> PhpRecordAccess e' p) <$> hoistExpr isLoop e
  PhpArrayIndex a i -> hoistPair isLoop PhpArrayIndex a i
  PhpBinOp op l r
    | op == "&&" || op == "||" || op == "??" ->
        -- Preserve short-circuiting: only hoist from the left operand.
        lmap (\l' -> PhpBinOp op l' r) <$> hoistExpr isLoop l
    | otherwise -> hoistPair isLoop (PhpBinOp op) l r
  PhpUnaryOp op e -> lmap (PhpUnaryOp op) <$> hoistExpr isLoop e
  PhpInstanceOf e cls -> lmap (\e' -> PhpInstanceOf e' cls) <$> hoistExpr isLoop e
  PhpClone e -> lmap PhpClone <$> hoistExpr isLoop e
  PhpTernary c t e -> lmap (\c' -> PhpTernary c' t e) <$> hoistExpr isLoop c
  PhpMatch s cases def -> lmap (\s' -> PhpMatch s' cases def) <$> hoistExpr isLoop s
  other -> pure (Tuple other [])

hoistPair
  :: Boolean
  -> (PhpExpr -> PhpExpr -> PhpExpr)
  -> PhpExpr
  -> PhpExpr
  -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistPair isLoop build a b = do
  Tuple a' pre1 <- hoistExpr isLoop a
  Tuple b' pre2 <- hoistExpr isLoop b
  pure (Tuple (build a' b') (pre1 <> pre2))

hoistClosureExpr
  :: Array String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistClosureExpr caps args ret body = do
  st <- get
  let
    -- Inside a closure returned from a function, any nested closure with
    -- captures (or inside a closure) needs global-slot CAFs; for a 0-arg
    -- Effect thunk with a loop (`tco_loop_*` or `while`), use `isLoop = true`
    -- so CAFs are hoisted to local slots before the loop AND backed by globals.
    excluded = Set.fromFoldable (map stripRef caps <> map _.name args)
    Tuple body' nextGid = runState
      (hoistBody st.purity st.nsPrefix excluded true (hasLoop body) body)
      st.nextGlobalId
  modify_ \s -> s { nextGlobalId = nextGid }
  pure (Tuple (PhpFunction caps args ret body') [])

hoistCallChain :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistCallChain isLoop expr = do
  st <- get
  let
    Tuple root stages = peelStages expr
  case root of
    PhpGlobalVar _ _ -> case isLoop, selectPureLocalPrefix st.purity st.cafLocals root stages of
      true, Just prefixLen
        | prefixExpr <- foldl PhpCall root (A.take prefixLen stages)
        , isHoistable st.purity true st.cafLocals prefixExpr -> do
            Tuple hoisted prePrefix <- hoistCandidate true prefixExpr
            rebuildStages hoisted (A.drop prefixLen stages) prePrefix
      _, _ -> rebuildStages root stages []
    PhpRecordAccess _ _ -> case A.uncons stages of
      Just { head: stage0, tail }
        | not (A.null tail)
        , all isDictOrFnArg stage0
        , isHoistable st.purity isLoop st.cafLocals (PhpCall root stage0) -> do
            Tuple hoisted preFirst <- hoistExpr isLoop (PhpCall root stage0)
            rebuildStages hoisted tail preFirst
      _ -> do
        Tuple root' preRoot <- hoistExpr isLoop root
        rebuildStages root' stages preRoot
    _ -> do
      Tuple root' preRoot <- hoistExpr isLoop root
      rebuildStages root' stages preRoot
  where
  isDictOrFnArg = case _ of
    PhpGlobalVar _ _ -> true
    PhpAssocArray _ -> true
    PhpRecordAccess _ _ -> true
    PhpPropertyAccess _ _ -> true
    PhpCall _ _ -> true
    _ -> false

  peelStages = case _ of
    PhpCall fn args ->
      let
        Tuple r ss = peelStages fn
      in
        Tuple r (A.snoc ss args)
    other -> Tuple other []

  rebuildStages acc stages pre = case A.uncons stages of
    Nothing -> pure (Tuple acc pre)
    Just { head: args, tail } -> do
      Tuple args' preArgs <- hoistExprArray isLoop args
      rebuildStages (PhpCall acc args') tail (pre <> preArgs)

hoistExprArray
  :: Boolean -> Array PhpExpr -> State HoistState (Tuple (Array PhpExpr) (Array PhpExpr))
hoistExprArray isLoop arr = do
  pairs <- traverse (hoistExpr isLoop) arr
  pure (Tuple (map fst pairs) (A.concatMap snd pairs))

hoistProps
  :: Boolean
  -> Array { key :: String, value :: PhpExpr }
  -> State HoistState (Tuple (Array { key :: String, value :: PhpExpr }) (Array PhpExpr))
hoistProps isLoop arr = do
  pairs <- traverse (\p -> lmap (\v -> p { value = v }) <$> hoistExpr isLoop p.value) arr
  pure (Tuple (map fst pairs) (A.concatMap snd pairs))
