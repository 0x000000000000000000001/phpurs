-- | Shared AST predicates, exit-return variable analysis, fresh temp helpers,
-- | and tail-jump slice parsing for `Phpurs.PhpPass.TcoRecordOpt`.
module Phpurs.PhpPass.TcoRecordOpt.Support
  ( CloneStep
  , TailJumpSlice
  , allocFreshOrDefault
  , collectReturnVars
  , countVarAssignsBlock
  , countVarRefsBlock
  , hasLabel
  , matchCloneStep
  , parseTailJumpAt
  , sumMaybes
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (freshLocalName, mentionsVar, stripRef)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (children, localChildren)

type CloneStep =
  { objVar :: String
  , parent :: String
  , writes :: Array { key :: String, rhs :: PhpExpr }
  , rest :: Array PhpExpr
  }

-- | Locate a tail-jump block ending in `PhpGoto label` inside a statement list
-- | and parse the staged `$__tco_i = expr` / `$param = $__tco_i` assignments.
type TailJumpSlice =
  { prefix :: Array PhpExpr
  , saves :: Array { tmp :: String, rhs :: PhpExpr }
  , assigns :: Array { param :: String, tmp :: String }
  , suffix :: Array PhpExpr
  }

-- | Return `base` directly when unused, otherwise allocate a fresh suffixed
-- | local name that preserves `base` as a prefix.
allocFreshOrDefault :: Set String -> String -> String
allocFreshOrDefault used base =
  if Set.member base used then freshLocalName used (base <> "_") else base

hasLabel :: String -> PhpExpr -> Boolean
hasLabel target = case _ of
  PhpLabel l -> l == target
  other -> any (hasLabel target) (children other)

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
          (\acc v -> if isPureReturnVar cur v stmts then Set.insert v acc else acc)
          cur
          (collectCopySources cur stmts)
      in
        if next == cur then cur else go next
    allValid = Set.filter (\v -> isPureReturnVar directRets v stmts) directRets
  in
    go allValid

findDirectRet :: PhpExpr -> Array String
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

collectCopySources :: Set String -> Array PhpExpr -> Array String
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

isPureReturnVar :: Set String -> String -> Array PhpExpr -> Boolean
isPureReturnVar retSet target = all checkStmt
  where
  rawPat = Pattern ("$" <> safeName target)
  checkStmt = case _ of
    PhpReturn (PhpVar v) | v == target -> true
    PhpAssign dst (PhpVar v) | v == target -> Set.member dst retSet
    PhpAssign v rhs | v == target -> checkExpr rhs
    PhpUnset v | v == target -> false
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
    PhpUnset v -> v /= target
    PhpRaw s -> not (String.contains rawPat s)
    PhpFunction caps _ _ _ -> not (any (\c -> stripRef c == target) caps)
    PhpCompactFunction caps _ _ _ -> not (any (\c -> stripRef c == target) caps)
    other -> all checkExpr (localChildren other)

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
        | isJust (String.stripPrefix (Pattern "__tco_") tmp) ->
            go init (A.snoc acc { param, tmp })
      _ -> Tuple cur acc

  peelTempSaves tmpSet arr = go arr []
    where
    go cur acc = case A.unsnoc cur of
      Just { init, last: PhpAssign tmp rhs }
        | Set.member tmp tmpSet ->
            go init (A.snoc acc { tmp, rhs })
      _ -> Tuple cur acc

sumMaybes :: Array (Maybe Int) -> Maybe Int
sumMaybes = foldl (\acc m -> (+) <$> acc <*> m) (Just 0)

matchCloneStep :: Set String -> Array PhpExpr -> Maybe CloneStep
matchCloneStep derived stmts = case A.uncons stmts of
  Just { head: PhpAssign objVar (PhpClone (PhpVar parent)), tail }
    | Set.member parent derived && not (Set.member objVar derived) ->
        let
          Tuple writes rest = peelWrites objVar tail
        in
          if A.null writes then Nothing
          else Just { objVar, parent, writes, rest }
  _ -> Nothing
  where
  peelWrites v arr = go arr []
    where
    go cur acc = case A.uncons cur of
      Just { head: PhpAssignExpr lhs rhs, tail }
        | Just key <- matchDirectProp v lhs
        , not (mentionsVar v rhs) ->
            go tail (A.snoc acc { key, rhs })
      _ -> Tuple acc cur
  matchDirectProp v = case _ of
    PhpPropertyAccess (PhpVar o) k | o == v -> Just k
    PhpRecordAccess (PhpVar o) k | o == v -> Just k
    _ -> Nothing

countVarRefsBlock :: Array PhpExpr -> Map String Int
countVarRefsBlock = foldl countExpr Map.empty
  where
  inc v m = Map.alter (\mb -> Just (fromMaybe 0 mb + 1)) v m
  countExpr m = case _ of
    PhpVar v -> inc v m
    PhpAssign v e -> countExpr (inc v m) e
    PhpUnset v -> inc v m
    PhpIf c t e -> foldl countExpr (foldl countExpr (countExpr m c) t) e
    PhpWhile c b -> foldl countExpr (countExpr m c) b
    PhpSwitch s cs md ->
      let
        m1 = foldl (\a c -> foldl countExpr (foldl countExpr a c.matchCases) c.stmts)
          (countExpr m s)
          cs
      in
        case md of
          Just d -> foldl countExpr m1 d
          Nothing -> m1
    PhpFunction caps _ _ _ -> foldl (\a c -> inc (stripRef c) a) m caps
    PhpCompactFunction caps _ _ _ -> foldl (\a c -> inc (stripRef c) a) m caps
    other -> foldl countExpr m (localChildren other)

countVarAssignsBlock :: Array PhpExpr -> Map String Int
countVarAssignsBlock = foldl countStmt Map.empty
  where
  inc v m = Map.alter (\mb -> Just (fromMaybe 0 mb + 1)) v m
  countStmt m = case _ of
    PhpAssign v _ -> inc v m
    PhpIf _ t e -> foldl countStmt (foldl countStmt m t) e
    PhpWhile _ b -> foldl countStmt m b
    PhpSwitch _ cs md ->
      let
        m1 = foldl (\a c -> foldl countStmt a c.stmts) m cs
      in
        case md of
          Just d -> foldl countStmt m1 d
          Nothing -> m1
    _ -> m
