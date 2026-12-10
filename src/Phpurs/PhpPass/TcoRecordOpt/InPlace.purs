-- | Sub-pass B of `TcoRecordOpt`: unique-ownership single-clone for non-escaping
-- | TCO record updates. Clones the parameter once on the first mutation and
-- | updates the owned copy in place on subsequent iterations, staging multi-field
-- | RHS reads to preserve simultaneous-update semantics. Emits `__owned_*` flag
-- | later peeled out of the loop by `PropPromote.PeelClones`.
module Phpurs.PhpPass.TcoRecordOpt.InPlace
  ( trySingleCloneParam
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars, containsGoto, mentionsVar, stripRef)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks)
import Phpurs.PhpPass.TcoRecordOpt.Support
  ( TailJumpSlice
  , allocFreshOrDefault
  , collectReturnVars
  , parseTailJumpAt
  , sumMaybes
  )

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
  else if any (mentionsVar objVar) beforeClone || any (mentionsVar objVar) afterWrites then Nothing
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
        | isDirectObjProp objVar lhs && not (mentionsVar objVar rhs) ->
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
      used0 = allMentionedVars body
      ownedVar = allocFreshOrDefault used0 ("__owned_" <> param)
      used1 = Set.insert ownedVar used0
      rewritten = rewriteSingleCloneBlock used1 label param ownedVar loopBody
    in
      Just (preLabel <> [ PhpAssign ownedVar (PhpBoolean false), PhpLabel label ] <> rewritten)

checkSingleCloneSafe :: String -> String -> Set String -> Array PhpExpr -> Maybe Int
checkSingleCloneSafe label param retVars stmts = case parseTailJumpAt label stmts of
  Just slice -> checkTailJumpClone label param retVars slice
  Nothing ->
    if any (containsGoto label) stmts then
      sumMaybes (map (checkSingleCloneStmt label param retVars) stmts)
    else if all (checkStmtSafe param retVars) stmts then Just 0
    else Nothing

checkTailJumpClone :: String -> String -> Set String -> TailJumpSlice -> Maybe Int
checkTailJumpClone label param retVars slice =
  let
    goStmt = checkSingleCloneStmt label param retVars
    suffRes = sumMaybes (map goStmt slice.suffix)
  in
    case A.find (\a -> a.param == param) slice.assigns of
      Nothing -> do
        p <- sumMaybes (map goStmt slice.prefix)
        if all (\s -> checkReadOnlyExpr param s.rhs) slice.saves then (\s -> p + s) <$> suffRes
        else Nothing
      Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
        Nothing -> Nothing
        Just sv -> case sv.rhs of
          PhpVar v | v == param -> do
            p <- sumMaybes (map goStmt slice.prefix)
            if all (\s -> s.tmp == pa.tmp || checkReadOnlyExpr param s.rhs) slice.saves then
              (\s -> p + s) <$> suffRes
            else Nothing
          PhpVar objVar | objVar /= param -> do
            cu <- matchCloneUpdate param objVar slice.prefix
            p1 <- sumMaybes (map goStmt cu.beforeClone)
            p2 <- sumMaybes (map goStmt cu.afterWrites)
            let
              writesOk = all (\w -> checkReadOnlyExpr param w.rhs) cu.fieldWrites
              savesOk = all
                ( \s ->
                    s.tmp == pa.tmp
                      || (not (mentionsVar objVar s.rhs) && checkReadOnlyExpr param s.rhs)
                )
                slice.saves
            if writesOk && savesOk then (\s -> p1 + p2 + 1 + s) <$> suffRes
            else Nothing
          _ -> Nothing

checkSingleCloneStmt :: String -> String -> Set String -> PhpExpr -> Maybe Int
checkSingleCloneStmt label param retVars = case _ of
  PhpIf c t e ->
    if not (checkReadOnlyExpr param c) then Nothing
    else (+) <$> goBlock t <*> goBlock e
  PhpWhile c b ->
    if not (checkReadOnlyExpr param c) then Nothing
    else goBlock b
  PhpSwitch s cs md ->
    if not (checkReadOnlyExpr param s) then Nothing
    else do
      cCounts <- traverse
        (\c -> if all (checkReadOnlyExpr param) c.matchCases then goBlock c.stmts else Nothing)
        cs
      dCount <- case md of
        Just d -> goBlock d
        Nothing -> pure 0
      pure (foldl (+) 0 cCounts + dCount)
  PhpGoto l | l == label -> Nothing
  stmt -> if checkStmtSafe param retVars stmt then Just 0 else Nothing
  where
  goBlock = checkSingleCloneSafe label param retVars

checkStmtSafe :: String -> Set String -> PhpExpr -> Boolean
checkStmtSafe param retVars = go
  where
  go = case _ of
    PhpReturn (PhpVar v) | v == param -> true
    PhpAssign dst (PhpVar v) | v == param -> Set.member dst retVars
    PhpAssign v _ | v == param -> false
    PhpAssign _ rhs -> checkReadOnlyExpr param rhs
    PhpAssignExpr lhs rhs -> not (mentionsVar param lhs) && checkReadOnlyExpr param rhs
    PhpUnset v -> v /= param
    PhpIf c t e -> checkReadOnlyExpr param c && all go t && all go e
    PhpWhile c b -> checkReadOnlyExpr param c && all go b
    PhpSwitch s cs md ->
      checkReadOnlyExpr param s
        && all (\c -> all (checkReadOnlyExpr param) c.matchCases && all go c.stmts) cs
        && case md of
          Just d -> all go d
          Nothing -> true
    PhpReturn e -> checkReadOnlyExpr param e
    PhpThrow e -> checkReadOnlyExpr param e
    other -> checkReadOnlyExpr param other

-- | Only property reads on `param` (never passing `param` whole, storing,
-- | splicing into `PhpRaw`, unsetting, or capturing it).
checkReadOnlyExpr :: String -> PhpExpr -> Boolean
checkReadOnlyExpr param = go
  where
  rawPat = Pattern ("$" <> safeName param)
  go = case _ of
    PhpPropertyAccess (PhpVar v) _ | v == param -> true
    PhpRecordAccess (PhpVar v) _ | v == param -> true
    PhpVar v -> v /= param
    PhpUnset v -> v /= param
    PhpRaw s -> not (String.contains rawPat s)
    PhpFunction caps _ _ _ -> not (any (\c -> stripRef c == param) caps)
    PhpCompactFunction caps _ _ _ -> not (any (\c -> stripRef c == param) caps)
    other -> all go (localChildren other)

rewriteSingleCloneBlock
  :: Set String -> String -> String -> String -> Array PhpExpr -> Array PhpExpr
rewriteSingleCloneBlock used label param ownedVar stmts = case parseTailJumpAt label stmts of
  Just slice -> rewriteSingleCloneJump used label param ownedVar slice
  Nothing -> map (mapBlocks (rewriteSingleCloneBlock used label param ownedVar)) stmts

rewriteSingleCloneJump
  :: Set String -> String -> String -> String -> TailJumpSlice -> Array PhpExpr
rewriteSingleCloneJump used label param ownedVar slice =
  let
    goStmt = mapBlocks (rewriteSingleCloneBlock used label param ownedVar)
    suffix' = map goStmt slice.suffix
    tailStmts =
      map (\s -> PhpAssign s.tmp s.rhs) slice.saves
        <> map (\a -> PhpAssign a.param (PhpVar a.tmp)) slice.assigns
        <> [ PhpGoto label ]
    fallback = map goStmt slice.prefix <> tailStmts <> suffix'
  in
    case A.find (\a -> a.param == param) slice.assigns of
      Just pa -> case A.find (\s -> s.tmp == pa.tmp) slice.saves of
        Just sv | PhpVar objVar <- sv.rhs, objVar /= param ->
          case matchCloneUpdate param objVar slice.prefix of
            Just cu ->
              map goStmt cu.beforeClone
                <> buildCloneWrites used param ownedVar objVar cu.fieldWrites
                <> map goStmt cu.afterWrites
                <> tailStmts
                <> suffix'
            Nothing -> fallback
        _ -> fallback
      Nothing -> fallback

buildCloneWrites
  :: Set String
  -> String
  -> String
  -> String
  -> Array { lhs :: PhpExpr, rhs :: PhpExpr }
  -> Array PhpExpr
buildCloneWrites used param ownedVar objVar fieldWrites =
  let
    cloneGuard = PhpIf (PhpUnaryOp "!" (PhpVar ownedVar))
      [ PhpAssign objVar (PhpClone (PhpVar param))
      , PhpAssign ownedVar (PhpBoolean true)
      ]
      [ PhpAssign objVar (PhpVar param) ]
  in
    if A.length fieldWrites <= 1 then
      [ cloneGuard ] <> map (\w -> PhpAssignExpr w.lhs w.rhs) fieldWrites
    else
      -- Stage all field RHS expressions before in-place mutation so
      -- simultaneous swaps like `r { a = r.b, b = r.a }` stay exact.
      let
        tmps = A.mapWithIndex
          (\i _ -> allocFreshOrDefault used ("__cu_" <> objVar <> "_" <> show i))
          fieldWrites
        stageStmts = A.zipWith (\t w -> PhpAssign t w.rhs) tmps fieldWrites
        applyStmts = A.zipWith (\t w -> PhpAssignExpr w.lhs (PhpVar t)) tmps fieldWrites
      in
        stageStmts <> [ cloneGuard ] <> applyStmts
