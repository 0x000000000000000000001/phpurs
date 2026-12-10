-- | In-place PHP copy-on-write lowering for `Data.Array.snoc`.
-- |
-- | In PHP, calling `Data_Array_snoc($v, $x)` bumps `$v`'s refcount to 2 across
-- | the call frame and forces an O(N) array copy on every append (`O(N^2)` in
-- | loops). Rewriting `$v = snoc($v, $x)` to `$v[] = $x;` and `return snoc($v, $x)`
-- | to `$v[] = $x; return $v;` preserves 100% purity via PHP COW (separating
-- | automatically if `$v` is shared) while appending in O(1) when unshared.
module Phpurs.PhpPass.BranchClean.SnocCow
  ( lowerSnocCow
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..), isJust, maybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), exactSuffix)
import Phpurs.PhpAst.Analysis (allMentionedVars, flattenCalls, freshLocalName)
import Phpurs.PhpAst.Names (safeFuncName, safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks)
import Phpurs.PhpPass.BranchClean.TcoTemps (exprReadsVar)

snocDirectFn :: String
snocDirectFn = "\\Data\\Array\\" <> safeFuncName "Data_Array_snoc" <> exactSuffix

lowerSnocCow :: Set String -> Array PhpExpr -> Array PhpExpr
lowerSnocCow refParams stmts
  | not (hasSnocInBlock stmts) = stmts
  | otherwise =
      let
        refVars = Set.union refParams (collectByRefCaptures stmts)
        tmpName = freshLocalName (allMentionedVars stmts) "__phpurs_snoc_"
      in
        rewriteBlock refVars tmpName stmts

hasSnocInBlock :: Array PhpExpr -> Boolean
hasSnocInBlock = any case _ of
  PhpAssign _ rhs -> isJust (matchSnocCall rhs)
  PhpReturn rhs -> isJust (matchSnocCall rhs)
  PhpIf _ t e -> hasSnocInBlock t || hasSnocInBlock e
  PhpWhile _ body -> hasSnocInBlock body
  PhpTryCatch tryB _ catchB -> hasSnocInBlock tryB || hasSnocInBlock catchB
  PhpSwitch _ cases mbDef ->
    any (\c -> hasSnocInBlock c.stmts) cases || maybe false hasSnocInBlock mbDef
  _ -> false

rewriteBlock :: Set String -> String -> Array PhpExpr -> Array PhpExpr
rewriteBlock refVars tmpName = A.concatMap (rewriteStmt refVars tmpName)

rewriteStmt :: Set String -> String -> PhpExpr -> Array PhpExpr
rewriteStmt refVars tmpName stmt = case stmt of
  PhpAssign v rhs
    | not (Set.member v refVars)
    , Just { arrVar, elem } <- matchSnocCall rhs
    , arrVar == v ->
        emitCowPush tmpName v elem
  PhpReturn rhs
    | Just { arrVar, elem } <- matchSnocCall rhs
    , not (Set.member arrVar refVars) ->
        emitCowPush tmpName arrVar elem <> [ PhpReturn (PhpVar arrVar) ]
  other -> [ mapBlocks (rewriteBlock refVars tmpName) other ]

emitCowPush :: String -> String -> PhpExpr -> Array PhpExpr
emitCowPush tmpName arrVar elem =
  let
    push val = PhpAssignExpr (PhpRaw ("$" <> safeName arrVar <> "[]")) val
  in
    if exprReadsVar arrVar elem then
      [ PhpAssign tmpName elem, push (PhpVar tmpName) ]
    else
      [ push elem ]

matchSnocCall :: PhpExpr -> Maybe { arrVar :: String, elem :: PhpExpr }
matchSnocCall expr = case expr of
  PhpDirectCall fn [ PhpVar arrVar, elem ] | fn == snocDirectFn -> Just { arrVar, elem }
  PhpNamedCall fn [ PhpVar arrVar, elem ] | fn == snocDirectFn -> Just { arrVar, elem }
  PhpCall _ _ -> case flattenCalls expr of
    Tuple (PhpGlobalVar (Just [ "Data", "Array" ]) "snoc") [ PhpVar arrVar, elem ] ->
      Just { arrVar, elem }
    _ -> Nothing
  _ -> Nothing

collectByRefCaptures :: Array PhpExpr -> Set String
collectByRefCaptures = foldl (\acc e -> Set.union acc (go e)) Set.empty
  where
  go = case _ of
    PhpFunction caps _ _ body ->
      Set.union (byRefCaps caps) (collectByRefCaptures body)
    PhpCompactFunction caps _ _ body ->
      Set.union (byRefCaps caps) (collectByRefCaptures body)
    other -> foldl (\acc c -> Set.union acc (go c)) Set.empty (localChildren other)
  byRefCaps caps = Set.fromFoldable (A.mapMaybe (String.stripPrefix (Pattern "&")) caps)
