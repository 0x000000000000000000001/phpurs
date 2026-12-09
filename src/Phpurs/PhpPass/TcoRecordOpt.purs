-- | General PHP-AST TCO record optimizations:
-- | 1. Nested/flat record literal scalarization for non-escaping TCO loop
-- |    accumulators: unboxes leaf paths before the loop, updates scalar locals
-- |    per iteration, and reconstructs the nested object tree once on exit if
-- |    at least one iteration executed.
-- | 2. Unique-ownership single-clone for non-escaping TCO record updates
-- |    (`$obj = clone $p; $obj->k = ...; $p = $obj; goto tco_loop`): clones `$p`
-- |    once on the first iteration and mutates the uniquely owned copy in place
-- |    on subsequent iterations, staging multi-field RHS reads to preserve
-- |    simultaneous-update semantics.
module Phpurs.PhpPass.TcoRecordOpt (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children, mapChildren)

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map optimizeDecl file.decls }

optimizeDecl :: PhpDecl -> PhpDecl
optimizeDecl decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl { expression = PhpNativeFunction name args ret (optimizeBody args body) }
  PhpPrivateFunction name args ret body ->
    decl { expression = PhpPrivateFunction name args ret (optimizeBody args body) }
  PhpUncurriedFunction name args ret body ->
    decl { expression = PhpUncurriedFunction name args ret (optimizeBody args body) }
  _ -> decl

optimizeBody :: Array { name :: String, type_ :: String } -> Array PhpExpr -> Array PhpExpr
optimizeBody args body = case A.uncons body of
  Just { head: PhpLabel label, tail }
    | String.take 9 label == "tco_loop_"
    , not (any (hasLabel label) tail)
    , not (any hasTryCatch tail) ->
        let
          paramNames = A.mapMaybe
            (\a -> if a.type_ == "&" then Nothing else Just a.name)
            args
          -- Try Sub-pass A (literal scalarization), then Sub-pass B (single-clone)
          -- on each eligible parameter.
          step acc p =
            case tryScalarizeParam label p acc of
              Just next -> next
              Nothing -> case trySingleCloneParam label p acc of
                Just next -> next
                Nothing -> acc
        in
          foldl step body paramNames
  _ -> body

hasLabel :: String -> PhpExpr -> Boolean
hasLabel target = case _ of
  PhpLabel l -> l == target
  other -> any (hasLabel target) (children other)

hasTryCatch :: PhpExpr -> Boolean
hasTryCatch = case _ of
  PhpTryCatch _ _ _ -> true
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any hasTryCatch (children other)

--------------------------------------------------------------------------------
-- Shared helpers: exit-return variable tracking & tail-jump parsing
--------------------------------------------------------------------------------

-- | Identify local variables (like `$__t2`) whose sole purpose is holding a
-- | branch result that is immediately returned (possibly chained `$__t1 = $__t2`).
collectReturnVars :: Array PhpExpr -> Set String
collectReturnVars stmts =
  let
    -- Collect variables directly returned by `PhpReturn (PhpVar v)`.
    directRets = Set.fromFoldable (A.concatMap findDirectRet stmts)
    -- Only trust a var as a pure return-slot if it is NEVER read anywhere
    -- outside `PhpReturn (PhpVar v)` or `PhpAssign otherRet (PhpVar v)`.
    go cur =
      let
        next = foldl
          ( \acc v ->
              if isPureReturnVar cur v stmts then Set.insert v acc else acc
          )
          cur
          (collectCopySources cur stmts)
      in
        if next == cur then cur else go next
    allValid = Set.filter (\v -> isPureReturnVar directRets v stmts) directRets
  in
    go allValid
  where
  findDirectRet = case _ of
    PhpReturn (PhpVar v) -> [ v ]
    PhpIf _ t e -> A.concatMap findDirectRet t <> A.concatMap findDirectRet e
    PhpWhile _ b -> A.concatMap findDirectRet b
    PhpSwitch _ cs md ->
      A.concatMap (\c -> A.concatMap findDirectRet c.stmts) cs
        <> case md of
          Just d -> A.concatMap findDirectRet d
          Nothing -> []
    _ -> []

  collectCopySources retSet = A.concatMap goExpr
    where
    goExpr = case _ of
      PhpAssign dst (PhpVar src) | Set.member dst retSet -> [ src ]
      PhpIf _ t e -> A.concatMap goExpr t <> A.concatMap goExpr e
      PhpWhile _ b -> A.concatMap goExpr b
      PhpSwitch _ cs md ->
        A.concatMap (\c -> A.concatMap goExpr c.stmts) cs
          <> case md of
            Just d -> A.concatMap goExpr d
            Nothing -> []
      _ -> []

  isPureReturnVar retSet target = all checkStmt
    where
    checkStmt = case _ of
      PhpReturn (PhpVar v) | v == target -> true
      PhpAssign dst (PhpVar v) | v == target -> Set.member dst retSet
      PhpAssign v rhs | v == target -> checkExpr rhs
      PhpIf c t e -> checkExpr c && all checkStmt t && all checkStmt e
      PhpWhile c b -> checkExpr c && all checkStmt b
      PhpSwitch s cs md ->
        checkExpr s
          && all (\c -> all checkExpr c.matchCases && all checkStmt c.stmts) cs
          && case md of
            Just d -> all checkStmt d
            Nothing -> true
      other -> checkExpr other

    checkExpr = case _ of
      PhpVar v -> v /= target
      PhpFunction caps _ _ body ->
        not (any (\c -> c == target || c == ("&" <> target)) caps) && all checkExpr body
      PhpCompactFunction caps _ _ body ->
        not (any (\c -> c == target || c == ("&" <> target)) caps) && all checkExpr body
      other -> all checkExpr (children other)

-- | Locate a tail-jump block ending in `PhpGoto label` inside a statement list
-- | and parse the staged `$__tco_i = expr` / `$param = $__tco_i` assignments.
type TailJumpSlice =
  { prefix :: Array PhpExpr
  , saves :: Array { tmp :: String, rhs :: PhpExpr }
  , assigns :: Array { param :: String, tmp :: String }
  , suffix :: Array PhpExpr
  }

parseTailJumpAt :: String -> Array PhpExpr -> Maybe TailJumpSlice
parseTailJumpAt label stmts =
  case A.findIndex (\s -> s == PhpGoto label) stmts of
    Nothing -> Nothing
    Just gotoIdx ->
      let
        beforeGoto = A.take gotoIdx stmts
        suffix = A.drop (gotoIdx + 1) stmts
        -- Walk backwards collecting `$param = $__tco_*`
        Tuple rem1 revAssigns = peelParamAssigns beforeGoto
        assigns = A.reverse revAssigns
        tmpSet = Set.fromFoldable (map _.tmp assigns)
        -- Walk backwards collecting `$__tco_* = rhs` for temps in `tmpSet`
        Tuple prefix revSaves = peelTempSaves tmpSet rem1
        saves = A.reverse revSaves
      in
        if A.length saves == Set.size tmpSet then
          Just { prefix, saves, assigns, suffix }
        else Nothing
  where
  peelParamAssigns arr = go arr []
    where
    go cur acc = case A.unsnoc cur of
      Just { init, last: PhpAssign param (PhpVar tmp) }
        | String.take 6 tmp == "__tco_" ->
            go init (A.snoc acc { param, tmp })
      _ -> Tuple cur acc

  peelTempSaves tmpSet arr = go arr []
    where
    go cur acc = case A.unsnoc cur of
      Just { init, last: PhpAssign tmp rhs }
        | Set.member tmp tmpSet ->
            go init (A.snoc acc { tmp, rhs })
      _ -> Tuple cur acc

--------------------------------------------------------------------------------
-- Sub-pass A: Nested/flat record literal scalarization
--------------------------------------------------------------------------------

data RecShape
  = RecLeaf
  | RecObj (Array { key :: String, shape :: RecShape })

derive instance eqRecShape :: Eq RecShape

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
  go RecLeaf idx =
    case A.index vars idx of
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
        pathToVar = Map.fromFoldable (A.zip leafPaths scalarVars)
        dirtyVar = "__sr_" <> param <> "_dirty"
        initStmts =
          A.zipWith (\v path -> PhpAssign v (buildAccessChain (PhpVar param) path)) scalarVars
            leafPaths
            <> [ PhpAssign dirtyVar (PhpBoolean false) ]
        reconstructed = PhpTernary (PhpVar dirtyVar) (rebuildAssocTree shape scalarVars)
          (PhpVar param)
        rewritten = rewriteScalarizeBlock label param shape pathToVar scalarVars dirtyVar
          reconstructed
          retVars
          loopBody
      in
        Just (preLabel <> initStmts <> [ PhpLabel label ] <> rewritten)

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
unifyShapes arr =
  let
    concrete = A.catMaybes arr
  in
    case A.uncons concrete of
      Nothing -> Nothing
      Just { head, tail } ->
        if all (_ == head) tail then Just head else Nothing

containsGoto :: String -> PhpExpr -> Boolean
containsGoto label = case _ of
  PhpGoto l -> l == label
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any (containsGoto label) (children other)

checkScalarizeSafe
  :: String -> String -> Set (Array String) -> Set String -> Array PhpExpr -> Boolean
checkScalarizeSafe label param leafPaths retVars = goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      all goStmt slice.prefix
        && all (\s -> goExpr s.rhs) slice.saves
        && all goStmt slice.suffix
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

rewriteScalarizeBlock
  :: String
  -> String
  -> RecShape
  -> Map (Array String) String
  -> Array String
  -> String
  -> PhpExpr
  -> Set String
  -> Array PhpExpr
  -> Array PhpExpr
rewriteScalarizeBlock label param shape pathToVar scalarVars dirtyVar reconstructed retVars =
  goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      let
        prefix' = map goStmt slice.prefix
        suffix' = map goStmt slice.suffix
        paramAssign = A.find (\a -> a.param == param) slice.assigns
        rewrittenJump = case paramAssign of
          Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
            Just sv | Just leafExprs <- extractLeafExprs shape sv.rhs ->
              let
                otherSaves = A.filter (\s -> s.tmp /= pa.tmp) slice.saves
                otherAssigns = A.filter (\a -> a.param /= param) slice.assigns
                leafTmps = A.mapWithIndex (\i _ -> "__srt_" <> pa.tmp <> "_" <> show i) leafExprs
                leafSaveStmts = A.zipWith (\t e -> PhpAssign t (goExpr e)) leafTmps leafExprs
                otherSaveStmts = map (\s -> PhpAssign s.tmp (goExpr s.rhs)) otherSaves
                otherAssignStmts = map (\a -> PhpAssign a.param (PhpVar a.tmp)) otherAssigns
                leafAssignStmts = A.zipWith (\v t -> PhpAssign v (PhpVar t)) scalarVars leafTmps
              in
                otherSaveStmts <> leafSaveStmts <> otherAssignStmts <> leafAssignStmts
                  <> [ PhpAssign dirtyVar (PhpBoolean true), PhpGoto label ]
            _ ->
              -- Unchanged self-assign or non-literal (already verified unchanged)
              map (\s -> PhpAssign s.tmp (goExpr s.rhs)) slice.saves
                <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) slice.assigns
                <> [ PhpGoto label ]
          Nothing ->
            map (\s -> PhpAssign s.tmp (goExpr s.rhs)) slice.saves
              <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) slice.assigns
              <> [ PhpGoto label ]
      in
        prefix' <> rewrittenJump <> suffix'
    Nothing -> map goStmt stmts

  goStmt = case _ of
    PhpReturn (PhpVar v) | v == param -> PhpReturn reconstructed
    PhpAssign dst (PhpVar v) | v == param && Set.member dst retVars -> PhpAssign dst reconstructed
    PhpIf c t e -> PhpIf (goExpr c) (goBlock t) (goBlock e)
    PhpWhile c b -> PhpWhile (goExpr c) (goBlock b)
    PhpSwitch s cs md ->
      PhpSwitch (goExpr s)
        (map (\c -> { matchCases: map goExpr c.matchCases, stmts: goBlock c.stmts }) cs)
        (map goBlock md)
    PhpAssign v rhs -> PhpAssign v (goExpr rhs)
    PhpAssignExpr lhs rhs -> PhpAssignExpr (goExpr lhs) (goExpr rhs)
    PhpReturn e -> PhpReturn (goExpr e)
    PhpThrow e -> PhpThrow (goExpr e)
    other -> goExpr other

  goExpr expr = case extractAccessPath param expr of
    Just path | Just sv <- Map.lookup path pathToVar -> PhpVar sv
    _ -> case expr of
      PhpFunction caps args ret body -> PhpFunction caps args ret body
      PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret body
      other -> mapChildren goExpr other

--------------------------------------------------------------------------------
-- Sub-pass B: Unique-ownership single-clone in TCO loops
--------------------------------------------------------------------------------

type CloneUpdateSlice =
  { beforeClone :: Array PhpExpr
  , objVar :: String
  , fieldWrites :: Array { lhs :: PhpExpr, rhs :: PhpExpr }
  , afterWrites :: Array PhpExpr
  }

-- | Match `$obj = clone $param; ($obj)->k1 = e1; ...; ($obj)->km = em;` inside
-- | a tail-jump prefix when `$param = $__tco_k` assigns `$__tco_k = $obj`.
matchCloneUpdate :: String -> String -> Array PhpExpr -> Maybe CloneUpdateSlice
matchCloneUpdate param objVar prefix = do
  cloneIdx <- A.findIndex isCloneAssign prefix
  let beforeClone = A.take cloneIdx prefix
  let rest = A.drop (cloneIdx + 1) prefix
  let Tuple writes afterWrites = peelObjWrites rest
  if A.null writes then Nothing
  else if any (mentionsAnyVar objVar) beforeClone || any (mentionsAnyVar objVar) afterWrites then
    Nothing
  else
    Just { beforeClone, objVar, fieldWrites: writes, afterWrites }
  where
  isCloneAssign = case _ of
    PhpAssign v (PhpClone (PhpVar p)) -> v == objVar && p == param
    _ -> false

  peelObjWrites arr = go arr []
    where
    go cur acc = case A.uncons cur of
      Just { head: PhpAssignExpr lhs rhs, tail }
        | isDirectObjProp objVar lhs && not (mentionsAnyVar objVar rhs) ->
            go tail (A.snoc acc { lhs, rhs })
      _ -> Tuple acc cur

  isDirectObjProp v = case _ of
    PhpPropertyAccess (PhpVar o) _ -> o == v
    PhpRecordAccess (PhpVar o) _ -> o == v
    _ -> false

trySingleCloneParam :: String -> String -> Array PhpExpr -> Maybe (Array PhpExpr)
trySingleCloneParam label param body = do
  labelIdx <- A.findIndex (\s -> s == PhpLabel label) body
  let preLabel = A.take labelIdx body
  let loopBody = A.drop (labelIdx + 1) body
  let retVars = collectReturnVars loopBody
  -- Verify every tail jump updating `param` is either unchanged or a clean clone+write,
  -- and at least one tail jump does a clone+write, and `param` never escapes.
  cloneCount <- checkSingleCloneSafe label param retVars loopBody
  if cloneCount <= 0 then Nothing
  else
    let
      ownedVar = "__owned_" <> param
      rewritten = rewriteSingleCloneBlock label param ownedVar loopBody
    in
      Just (preLabel <> [ PhpAssign ownedVar (PhpBoolean false), PhpLabel label ] <> rewritten)

checkSingleCloneSafe :: String -> String -> Set String -> Array PhpExpr -> Maybe Int
checkSingleCloneSafe label param retVars = goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      let
        suffRes = sumMaybes (map goStmt slice.suffix)
      in
        case A.find (\a -> a.param == param) slice.assigns of
          Nothing -> do
            p <- sumMaybes (map goStmt slice.prefix)
            if all (\s -> checkReadOnlyExpr s.rhs) slice.saves then
              (\s -> p + s) <$> suffRes
            else Nothing
          Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
            Nothing -> Nothing
            Just sv -> case sv.rhs of
              PhpVar v | v == param -> do
                p <- sumMaybes (map goStmt slice.prefix)
                if all (\s -> s.tmp == pa.tmp || checkReadOnlyExpr s.rhs) slice.saves then
                  (\s -> p + s) <$> suffRes
                else Nothing
              PhpVar objVar | objVar /= param -> do
                cu <- matchCloneUpdate param objVar slice.prefix
                p1 <- sumMaybes (map goStmt cu.beforeClone)
                p2 <- sumMaybes (map goStmt cu.afterWrites)
                let
                  writesOk = all (\w -> checkReadOnlyExpr w.rhs) cu.fieldWrites
                  savesOk = all
                    ( \s ->
                        if s.tmp == pa.tmp then true
                        else not (mentionsAnyVar objVar s.rhs) && checkReadOnlyExpr s.rhs
                    )
                    slice.saves
                if writesOk && savesOk then (\s -> p1 + p2 + 1 + s) <$> suffRes
                else Nothing
              _ -> Nothing
    Nothing ->
      if any (containsGoto label) stmts then sumMaybes (map goStmt stmts)
      else if all (\s -> checkStmtSafe s) stmts then Just 0
      else Nothing

  goStmt = case _ of
    PhpIf c t e ->
      if not (checkReadOnlyExpr c) then Nothing
      else (+) <$> goBlock t <*> goBlock e
    PhpWhile c b ->
      if not (checkReadOnlyExpr c) then Nothing
      else goBlock b
    PhpSwitch s cs md ->
      if not (checkReadOnlyExpr s) then Nothing
      else do
        cCounts <- traverseMaybe
          ( \c ->
              if all checkReadOnlyExpr c.matchCases then goBlock c.stmts else Nothing
          )
          cs
        dCount <- case md of
          Just d -> goBlock d
          Nothing -> pure 0
        pure (foldl (+) 0 cCounts + dCount)
    PhpGoto l | l == label -> Nothing
    stmt -> if checkStmtSafe stmt then Just 0 else Nothing

  checkStmtSafe = case _ of
    PhpReturn (PhpVar v) | v == param -> true
    PhpAssign dst (PhpVar v) | v == param -> Set.member dst retVars
    PhpAssign v _ | v == param -> false
    PhpAssign _ rhs -> checkReadOnlyExpr rhs
    PhpAssignExpr lhs rhs -> not (mentionsAnyVar param lhs) && checkReadOnlyExpr rhs
    PhpIf c t e -> checkReadOnlyExpr c && all checkStmtSafe t && all checkStmtSafe e
    PhpWhile c b -> checkReadOnlyExpr c && all checkStmtSafe b
    PhpSwitch s cs md ->
      checkReadOnlyExpr s
        && all (\c -> all checkReadOnlyExpr c.matchCases && all checkStmtSafe c.stmts) cs
        && case md of
          Just d -> all checkStmtSafe d
          Nothing -> true
    PhpReturn e -> checkReadOnlyExpr e
    PhpThrow e -> checkReadOnlyExpr e
    other -> checkReadOnlyExpr other

  -- Only property reads on `param` (never passing `param` whole, storing, or capturing it).
  checkReadOnlyExpr = case _ of
    PhpPropertyAccess (PhpVar v) _ | v == param -> true
    PhpRecordAccess (PhpVar v) _ | v == param -> true
    PhpVar v -> v /= param
    PhpFunction caps _ _ body ->
      not (any (\c -> c == param || c == ("&" <> param)) caps) && all checkReadOnlyExpr body
    PhpCompactFunction caps _ _ body ->
      not (any (\c -> c == param || c == ("&" <> param)) caps) && all checkReadOnlyExpr body
    other -> all checkReadOnlyExpr (children other)

rewriteSingleCloneBlock :: String -> String -> String -> Array PhpExpr -> Array PhpExpr
rewriteSingleCloneBlock label param ownedVar = goBlock
  where
  goBlock stmts = case parseTailJumpAt label stmts of
    Just slice ->
      let
        suffix' = map goStmt slice.suffix
        tailStmts =
          map (\s -> PhpAssign s.tmp s.rhs) slice.saves
            <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) slice.assigns
            <> [ PhpGoto label ]
      in
        case A.find (\a -> a.param == param) slice.assigns of
          Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
            Just sv | PhpVar objVar <- sv.rhs, objVar /= param ->
              case matchCloneUpdate param objVar slice.prefix of
                Just cu ->
                  let
                    cloneGuard = PhpIf (PhpUnaryOp "!" (PhpVar ownedVar))
                      [ PhpAssign objVar (PhpClone (PhpVar param))
                      , PhpAssign ownedVar (PhpBoolean true)
                      ]
                      [ PhpAssign objVar (PhpVar param) ]
                    writeStmts =
                      if A.length cu.fieldWrites <= 1 then
                        [ cloneGuard ] <> map (\w -> PhpAssignExpr w.lhs w.rhs) cu.fieldWrites
                      else
                        -- Stage all field RHS expressions before in-place mutation so
                        -- simultaneous swaps like `r { a = r.b, b = r.a }` stay exact.
                        let
                          tmps = A.mapWithIndex
                            (\i _ -> "__cu_" <> objVar <> "_" <> show i)
                            cu.fieldWrites
                          stageStmts = A.zipWith (\t w -> PhpAssign t w.rhs) tmps cu.fieldWrites
                          applyStmts = A.zipWith (\t w -> PhpAssignExpr w.lhs (PhpVar t)) tmps
                            cu.fieldWrites
                        in
                          stageStmts <> [ cloneGuard ] <> applyStmts
                  in
                    map goStmt cu.beforeClone <> writeStmts <> map goStmt cu.afterWrites
                      <> tailStmts
                      <> suffix'
                Nothing -> map goStmt slice.prefix <> tailStmts <> suffix'
            _ -> map goStmt slice.prefix <> tailStmts <> suffix'
          Nothing -> map goStmt slice.prefix <> tailStmts <> suffix'
    Nothing -> map goStmt stmts

  goStmt = case _ of
    PhpIf c t e -> PhpIf c (goBlock t) (goBlock e)
    PhpWhile c b -> PhpWhile c (goBlock b)
    PhpSwitch s cs md ->
      PhpSwitch s
        (map (\c -> c { stmts = goBlock c.stmts }) cs)
        (map goBlock md)
    other -> other

mentionsAnyVar :: String -> PhpExpr -> Boolean
mentionsAnyVar target = go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    PhpCompactFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    other -> any go (children other)

traverseMaybe :: forall a b. (a -> Maybe b) -> Array a -> Maybe (Array b)
traverseMaybe f arr = go arr []
  where
  go xs acc = case A.uncons xs of
    Nothing -> Just acc
    Just { head, tail } -> case f head of
      Just y -> go tail (A.snoc acc y)
      Nothing -> Nothing

sumMaybes :: Array (Maybe Int) -> Maybe Int
sumMaybes = foldl (\acc m -> (+) <$> acc <*> m) (Just 0)
