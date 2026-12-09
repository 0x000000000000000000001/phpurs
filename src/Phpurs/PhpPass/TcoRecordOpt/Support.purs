-- | Shared AST predicates, exit-return variable analysis, and tail-jump slice
-- | parsing for `Phpurs.PhpPass.TcoRecordOpt`.
module Phpurs.PhpPass.TcoRecordOpt.Support
  ( TailJumpSlice
  , collectReturnVars
  , containsGoto
  , hasLabel
  , hasTryCatch
  , mentionsAnyVar
  , parseTailJumpAt
  , sumMaybes
  , traverseMaybe
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)

-- | Locate a tail-jump block ending in `PhpGoto label` inside a statement list
-- | and parse the staged `$__tco_i = expr` / `$param = $__tco_i` assignments.
type TailJumpSlice =
  { prefix :: Array PhpExpr
  , saves :: Array { tmp :: String, rhs :: PhpExpr }
  , assigns :: Array { param :: String, tmp :: String }
  , suffix :: Array PhpExpr
  }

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

containsGoto :: String -> PhpExpr -> Boolean
containsGoto label = case _ of
  PhpGoto l -> l == label
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any (containsGoto label) (children other)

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
