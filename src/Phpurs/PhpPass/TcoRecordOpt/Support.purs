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
import Phpurs.PhpAst.Traversal (children, foldlLocalChildren)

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

type ReturnScan =
  { directRets :: Set String
  , impure :: Set String
  , rawSnippets :: Array String
  , copyTargets :: Map String (Set String)
  , copySources :: Map String (Set String)
  }

-- | Identify local variables (like `$__t2`) whose sole purpose is holding a
-- | branch result that is immediately returned (possibly chained `$__t1 = $__t2`).
collectReturnVars :: Array PhpExpr -> Set String
collectReturnVars stmts =
  let
    emptyScan =
      { directRets: Set.empty
      , impure: Set.empty
      , rawSnippets: []
      , copyTargets: Map.empty
      , copySources: Map.empty
      }
    scan = foldl scanReturnStmt emptyScan stmts
    allValid = Set.filter (isPureReturnCandidate scan scan.directRets) scan.directRets
  in
    if Set.isEmpty allValid then Set.empty
    else propagateReturnVars scan allValid allValid

isPureReturnCandidate :: ReturnScan -> Set String -> String -> Boolean
isPureReturnCandidate scan retSet v =
  not (Set.member v scan.impure)
    && not
      ( not (A.null scan.rawSnippets)
          && any (String.contains (Pattern ("$" <> safeName v))) scan.rawSnippets
      )
    && all (flip Set.member retSet) (fromMaybe Set.empty (Map.lookup v scan.copyTargets))

propagateReturnVars :: ReturnScan -> Set String -> Set String -> Set String
propagateReturnVars scan cur frontier =
  let
    res = foldl stepDst { cur, nextFrontier: Set.empty } frontier
  in
    if Set.isEmpty res.nextFrontier then res.cur
    else propagateReturnVars scan res.cur res.nextFrontier
  where
  stepDst state dst =
    foldl
      ( \st src ->
          if Set.member src st.cur || not (isPureReturnCandidate scan cur src) then st
          else
            { cur: Set.insert src st.cur
            , nextFrontier: Set.insert src st.nextFrontier
            }
      )
      state
      (fromMaybe Set.empty (Map.lookup dst scan.copySources))

scanReturnStmt :: ReturnScan -> PhpExpr -> ReturnScan
scanReturnStmt st = case _ of
  PhpReturn (PhpVar v) -> st { directRets = Set.insert v st.directRets }
  PhpAssign dst (PhpVar src) ->
    st
      { copyTargets = insertMulti src dst st.copyTargets
      , copySources = insertMulti dst src st.copySources
      }
  PhpAssign _ rhs -> scanReturnExpr st rhs
  PhpUnset v -> st { impure = Set.insert v st.impure }
  PhpIf c t e -> foldl scanReturnStmt (foldl scanReturnStmt (scanReturnExpr st c) t) e
  PhpWhile c b -> foldl scanReturnStmt (scanReturnExpr st c) b
  PhpSwitch s cs md ->
    let
      st1 = foldl
        (\acc c -> foldl scanReturnStmt (foldl scanReturnExpr acc c.matchCases) c.stmts)
        (scanReturnExpr st s)
        cs
    in
      case md of
        Just d -> foldl scanReturnStmt st1 d
        Nothing -> st1
  other -> scanReturnExpr st other
  where
  insertMulti k v m = Map.alter (\mb -> Just (Set.insert v (fromMaybe Set.empty mb))) k m

scanReturnExpr :: ReturnScan -> PhpExpr -> ReturnScan
scanReturnExpr st = case _ of
  PhpVar v -> st { impure = Set.insert v st.impure }
  PhpUnset v -> st { impure = Set.insert v st.impure }
  PhpRaw s -> st { rawSnippets = A.snoc st.rawSnippets s }
  PhpFunction caps _ _ _ ->
    st { impure = foldl (\s c -> Set.insert (stripRef c) s) st.impure caps }
  PhpCompactFunction caps _ _ _ ->
    st { impure = foldl (\s c -> Set.insert (stripRef c) s) st.impure caps }
  other -> foldlLocalChildren scanReturnExpr st other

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
    other -> foldlLocalChildren countExpr m other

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
