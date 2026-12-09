-- | Statement and expression rewriting for `HoistCafs`, traversing function
-- | bodies and top-level values to hoist eligible closed subexpressions.
module Phpurs.PhpPass.HoistCafs.Rewrite
  ( hoistBody
  , hoistNestedFunctions
  ) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Foldable (all)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpPass.HoistCafs.Eligibility (collectImmutableLocals, hasLoop, isHoistable)
import Phpurs.PhpPass.HoistCafs.Slots
  ( HoistState
  , emitClosureHoist
  , emitLoopHoist
  , emitStaticHoist
  , traverseArray
  )

-- | Recurse into top-level values (e.g. records holding dictionary methods) to
-- | optimize value-taking closures (`length args > 0`) and 0-arg thunks with loops.
hoistNestedFunctions :: String -> PhpExpr -> State Int PhpExpr
hoistNestedFunctions nsPrefix = go
  where
  go = case _ of
    PhpFunction caps args ret body -> hoistNestedFn nsPrefix caps args ret body
    PhpIf cond yes no ->
      PhpIf <$> go cond <*> traverseArray go yes <*> traverseArray go no
    PhpSwitch subj cases mbDef -> hoistNestedSwitch go subj cases mbDef
    PhpWhile cond body -> PhpWhile <$> go cond <*> traverseArray go body
    PhpTryCatch tryBody errVar catchBody ->
      PhpTryCatch <$> traverseArray go tryBody <*> pure errVar <*> traverseArray go catchBody
    PhpAssign v e -> PhpAssign v <$> go e
    PhpAssignExpr lhs rhs -> PhpAssignExpr <$> go lhs <*> go rhs
    PhpReturn e -> PhpReturn <$> go e
    PhpThrow e -> PhpThrow <$> go e
    PhpCall fn args -> PhpCall <$> go fn <*> traverseArray go args
    PhpNamedCall name args -> PhpNamedCall name <$> traverseArray go args
    PhpDirectCall name args -> PhpDirectCall name <$> traverseArray go args
    PhpNew cls args -> PhpNew cls <$> traverseArray go args
    PhpArray xs -> PhpArray <$> traverseArray go xs
    PhpAssocArray ps ->
      PhpAssocArray <$> traverseArray (\p -> (\v -> p { value = v }) <$> go p.value) ps
    PhpPropertyAccess e p -> (\e' -> PhpPropertyAccess e' p) <$> go e
    PhpRecordAccess e p -> (\e' -> PhpRecordAccess e' p) <$> go e
    PhpArrayIndex a i -> PhpArrayIndex <$> go a <*> go i
    PhpBinOp op l r -> PhpBinOp op <$> go l <*> go r
    PhpUnaryOp op e -> PhpUnaryOp op <$> go e
    PhpInstanceOf e cls -> (\e' -> PhpInstanceOf e' cls) <$> go e
    PhpClone e -> PhpClone <$> go e
    PhpTernary c t e -> PhpTernary <$> go c <*> go t <*> go e
    other -> pure other

hoistNestedFn
  :: String
  -> Array String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> State Int PhpExpr
hoistNestedFn nsPrefix caps args ret body
  | A.length args > 0 = do
      -- Top-level closed closures inside a module-level `PhpGlobalAssign`
      -- are instantiated once at module load, so `static` inside them is
      -- per-process; closures with captures or inside functions use
      -- `inClosure = true` (`$GLOBALS` slots) since PHP binds `static` per
      -- closure instance.
      let
        inClos = not (A.null caps)
        excluded = Set.fromFoldable (caps <> map _.name args)
      body' <- hoistBody nsPrefix excluded inClos (hasLoop body) body
      pure (PhpFunction caps args ret body')
  | hasLoop body = do
      let excluded = Set.fromFoldable (caps <> map _.name args)
      body' <- hoistBody nsPrefix excluded true true body
      pure (PhpFunction caps args ret body')
  | otherwise = do
      body' <- traverseArray (hoistNestedFunctions nsPrefix) body
      pure (PhpFunction caps args ret body')

hoistNestedSwitch
  :: (PhpExpr -> State Int PhpExpr)
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> State Int PhpExpr
hoistNestedSwitch go subj cases mbDef = do
  subj' <- go subj
  cases' <- traverseArray
    (\c -> (\stmts' -> c { stmts = stmts' }) <$> traverseArray go c.stmts)
    cases
  mbDef' <- case mbDef of
    Just def -> Just <$> traverseArray go def
    Nothing -> pure Nothing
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
  :: String -> Set String -> Boolean -> Boolean -> Array PhpExpr -> State Int (Array PhpExpr)
hoistBody nsPrefix excluded inClosure isLoop stmts = do
  gid <- get
  let
    imm = if isLoop then Set.empty else collectImmutableLocals excluded stmts
    Tuple rewritten st = runState (hoistStmts isLoop stmts)
      { nsPrefix
      , inClosure
      , nextId: 0
      , nextGlobalId: gid
      , loopInits: []
      , immutableLocals: imm
      , cafLocals: Set.empty
      }
  modify_ (\_ -> st.nextGlobalId)
  pure (if A.null st.loopInits then rewritten else st.loopInits <> rewritten)

scopedStmts :: Boolean -> Array PhpExpr -> State HoistState (Array PhpExpr)
scopedStmts isLoop xs = do
  saved <- _.cafLocals <$> get
  res <- hoistStmts isLoop xs
  modify_ \s -> s { cafLocals = saved }
  pure res

isCafRef :: Set String -> PhpExpr -> Boolean
isCafRef cafLocals = case _ of
  PhpVar w -> String.take 13 w == "__phpurs_caf_" || Set.member w cafLocals
  _ -> false

hoistStmts :: Boolean -> Array PhpExpr -> State HoistState (Array PhpExpr)
hoistStmts isLoop stmts = A.concat <$> traverseArray (hoistStmt isLoop) stmts

hoistStmt :: Boolean -> PhpExpr -> State HoistState (Array PhpExpr)
hoistStmt isLoop stmt = case stmt of
  PhpLabel _ -> do
    modify_ \s -> s { cafLocals = Set.empty }
    pure [ stmt ]
  PhpIf cond yes no -> do
    Tuple cond' pre <- hoistExpr isLoop cond
    yes' <- scopedStmts isLoop yes
    no' <- scopedStmts isLoop no
    pure (pre <> [ PhpIf cond' yes' no' ])
  PhpSwitch subj cases mbDef -> hoistSwitchStmt isLoop subj cases mbDef
  PhpWhile cond body -> do
    Tuple cond' pre <- hoistExpr isLoop cond
    body' <- scopedStmts isLoop body
    pure (pre <> [ PhpWhile cond' body' ])
  PhpTryCatch tryBody errVar catchBody -> do
    tryBody' <- scopedStmts isLoop tryBody
    catchBody' <- scopedStmts isLoop catchBody
    pure [ PhpTryCatch tryBody' errVar catchBody' ]
  PhpAssign v e -> do
    Tuple e' pre <- hoistExpr isLoop e
    when (not isLoop) do
      st <- get
      when (Set.member v st.immutableLocals && isCafRef st.cafLocals e') do
        modify_ \s -> s { cafLocals = Set.insert v s.cafLocals }
    pure (pre <> [ PhpAssign v e' ])
  PhpAssignExpr lhs rhs -> do
    Tuple rhs' pre <- hoistExpr isLoop rhs
    pure (pre <> [ PhpAssignExpr lhs rhs' ])
  PhpReturn e -> do
    Tuple e' pre <- hoistExpr isLoop e
    pure (pre <> [ PhpReturn e' ])
  PhpThrow e -> do
    Tuple e' pre <- hoistExpr isLoop e
    pure (pre <> [ PhpThrow e' ])
  other -> do
    Tuple other' pre <- hoistExpr isLoop other
    pure (pre <> [ other' ])

hoistSwitchStmt
  :: Boolean
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> State HoistState (Array PhpExpr)
hoistSwitchStmt isLoop subj cases mbDef = do
  Tuple subj' pre <- hoistExpr isLoop subj
  cases' <- traverseArray
    (\c -> (\stmts' -> c { stmts = stmts' }) <$> scopedStmts isLoop c.stmts)
    cases
  mbDef' <- case mbDef of
    Just def -> Just <$> scopedStmts isLoop def
    Nothing -> pure Nothing
  pure (pre <> [ PhpSwitch subj' cases' mbDef' ])

hoistExpr :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistExpr isLoop expr = do
  st <- get
  if isHoistable isLoop st.cafLocals expr then hoistCandidate isLoop expr
  else hoistSubExpr isLoop expr

hoistCandidate :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistCandidate isLoop expr = do
  st <- get
  let
    idx = st.nextId
    varName = (if isLoop then "__phpurs_licm_" else "__phpurs_caf_") <> show idx
    flagName = varName <> "_init"
    Tuple expr' gidAfterNested = runState (hoistNestedFunctions st.nsPrefix expr) st.nextGlobalId
  if isLoop then emitLoopHoist st idx varName flagName expr' gidAfterNested
  else if st.inClosure then emitClosureHoist st idx varName expr' gidAfterNested
  else emitStaticHoist idx varName flagName expr' gidAfterNested

hoistSubExpr :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistSubExpr isLoop expr = case expr of
  PhpFunction caps args ret body -> hoistClosureExpr caps args ret body
  PhpCompactFunction caps args ret body -> pure (Tuple (PhpCompactFunction caps args ret body) [])
  PhpCall _ _ -> hoistCallChain isLoop expr
  PhpNamedCall name args -> mapFst (PhpNamedCall name) <$> hoistExprArray isLoop args
  PhpDirectCall name args -> mapFst (PhpDirectCall name) <$> hoistExprArray isLoop args
  PhpNew cls args -> mapFst (PhpNew cls) <$> hoistExprArray isLoop args
  PhpArray args -> mapFst PhpArray <$> hoistExprArray isLoop args
  PhpAssocArray props -> mapFst PhpAssocArray <$> hoistProps isLoop props
  PhpPropertyAccess e p -> mapFst (\e' -> PhpPropertyAccess e' p) <$> hoistExpr isLoop e
  PhpRecordAccess e p -> mapFst (\e' -> PhpRecordAccess e' p) <$> hoistExpr isLoop e
  PhpArrayIndex a i -> hoistPair isLoop PhpArrayIndex a i
  PhpBinOp op l r
    | op == "&&" || op == "||" ->
        -- Preserve short-circuiting: only hoist from the left operand.
        mapFst (\l' -> PhpBinOp op l' r) <$> hoistExpr isLoop l
    | otherwise -> hoistPair isLoop (PhpBinOp op) l r
  PhpUnaryOp op e -> mapFst (PhpUnaryOp op) <$> hoistExpr isLoop e
  PhpInstanceOf e cls -> mapFst (\e' -> PhpInstanceOf e' cls) <$> hoistExpr isLoop e
  PhpClone e -> mapFst PhpClone <$> hoistExpr isLoop e
  PhpTernary c t e -> mapFst (\c' -> PhpTernary c' t e) <$> hoistExpr isLoop c
  PhpMatch s cases def -> mapFst (\s' -> PhpMatch s' cases def) <$> hoistExpr isLoop s
  other -> pure (Tuple other [])

mapFst :: forall a b c. (a -> c) -> Tuple a b -> Tuple c b
mapFst f (Tuple a b) = Tuple (f a) b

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
    excluded = Set.fromFoldable (caps <> map _.name args)
    Tuple body' nextGid = runState
      (hoistBody st.nsPrefix excluded true (hasLoop body) body)
      st.nextGlobalId
  modify_ \s -> s { nextGlobalId = nextGid }
  pure (Tuple (PhpFunction caps args ret body') [])

hoistCallChain :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistCallChain isLoop expr = do
  st <- get
  let
    Tuple root stages = peelStages expr
  case root of
    PhpGlobalVar _ _ -> rebuildStages root stages []
    PhpRecordAccess _ _ -> case A.uncons stages of
      Just { head: stage0, tail }
        | not (A.null tail)
        , all isDictOrFnArg stage0
        , isHoistable isLoop st.cafLocals (PhpCall root stage0) -> do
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
hoistExprArray isLoop arr = go arr [] []
  where
  go xs acc pre = case A.uncons xs of
    Nothing -> pure (Tuple acc pre)
    Just { head, tail } -> do
      Tuple h' p <- hoistExpr isLoop head
      go tail (A.snoc acc h') (pre <> p)

hoistProps
  :: Boolean
  -> Array { key :: String, value :: PhpExpr }
  -> State HoistState (Tuple (Array { key :: String, value :: PhpExpr }) (Array PhpExpr))
hoistProps isLoop arr = go arr [] []
  where
  go xs acc pre = case A.uncons xs of
    Nothing -> pure (Tuple acc pre)
    Just { head, tail } -> do
      Tuple v' p <- hoistExpr isLoop head.value
      go tail (A.snoc acc (head { value = v' })) (pre <> p)
