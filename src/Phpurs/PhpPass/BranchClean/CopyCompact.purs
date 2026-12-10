-- | General PHP-AST copy compaction and 1-arm `match` statement lowering:
-- |   1. Dead `__tco_var_*` entry round-trip elimination after unused TCO label removal.
-- |   2. Single-use pure copy compaction into terminal `return` statements.
-- |   3. Statement-level 1-arm `match` lowering for identity-default and self-assign shapes.
-- |
-- | Runs late inside `BranchClean` across all functions after label removal and
-- | branch lowering, complementing `CopyCleanup` (which runs early before
-- | `ArrayRefs` exclusively on private enum-region workers/constructors).
module Phpurs.PhpPass.BranchClean.CopyCompact
  ( compactTerminalCopies
  , elimDeadTcoEntryCopies
  , lowerSingleArmMatchStmt
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (stripRef, substLocalVar)
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks)
import Phpurs.PhpPass.BranchClean.TcoTemps (exprReadsVar, isPureOrderFree)

-- | Drop dead leading `$__tco_var_* = $p; ...; $p = $__tco_var_*;` round-trips
-- | left behind when `stripUnusedLabels` deletes an unused `tco_loop_*:` label.
elimDeadTcoEntryCopies :: Array PhpExpr -> Array PhpExpr
elimDeadTcoEntryCopies stmts
  | A.length stmts < 2 = stmts
  | otherwise =
      case matchRoundTrip stmts of
        Just k ->
          let
            after = A.drop (2 * k) stmts
            temps = A.mapMaybe tempOf (A.take k stmts)
          in
            if any (\t -> any (exprReadsVar t) after) temps then stmts
            else after
        Nothing -> stmts
      where
      tempOf = case _ of
        PhpAssign t (PhpVar _) -> Just t
        _ -> Nothing

      matchRoundTrip xs =
        let
          maxK = A.length xs / 2
          findK k
            | k <= 0 = Nothing
            | otherwise =
                let
                  saves = A.slice 0 k xs
                  restores = A.slice k (2 * k) xs
                  okPair (PhpAssign t (PhpVar p)) (PhpAssign p' (PhpVar t')) =
                    isJust (String.stripPrefix (Pattern "__tco_var_") t) && t == t' && p == p' && t
                      /= p
                  okPair _ _ = false
                  pairsOk = all identity (A.zipWith okPair saves restores)
                  temps = Set.fromFoldable (A.mapMaybe tempOf saves)
                  params = Set.fromFoldable
                    ( A.mapMaybe
                        ( case _ of
                            PhpAssign _ (PhpVar p) -> Just p
                            _ -> Nothing
                        )
                        saves
                    )
                in
                  if
                    pairsOk && Set.size temps == k && Set.size params == k && Set.isEmpty
                      (Set.intersection temps params) then Just k
                  else findK (k - 1)
        in
          findK maxK

-- | Compact single-use pure copy assignments immediately preceding `return`,
-- | preserving writes to `&`-reference parameters and closure captures.
compactTerminalCopies :: Set String -> Array PhpExpr -> Array PhpExpr
compactTerminalCopies refParams stmts =
  let
    protected = Set.union refParams (collectCapturedVars stmts)
  in
    compactBlock protected stmts

compactBlock :: Set String -> Array PhpExpr -> Array PhpExpr
compactBlock captured stmts =
  let
    recursed = map (mapBlocks (compactBlock captured)) stmts
  in
    case A.unsnoc recursed of
      Just { init, last: PhpReturn retExpr } ->
        let
          Tuple kept finalRet = foldBack captured init retExpr
        in
          A.snoc kept (PhpReturn finalRet)
      _ -> recursed

foldBack :: Set String -> Array PhpExpr -> PhpExpr -> Tuple (Array PhpExpr) PhpExpr
foldBack captured stmts retExpr = case A.unsnoc stmts of
  Just { init, last: PhpAssign v rhs }
    | not (Set.member v captured)
    , isPureCopyExpr rhs ->
        let
          uses = countLocalReads v retExpr
        in
          if uses == 0 && isTotalPureCopy rhs then
            foldBack captured init retExpr
          else if uses == 1 && (isTotalPureCopy rhs || unconditionalRead v retExpr) then
            foldBack captured init (substLocalVar v rhs retExpr)
          else
            Tuple stmts retExpr
  _ -> Tuple stmts retExpr

isTotalPureCopy :: PhpExpr -> Boolean
isTotalPureCopy = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpRaw s -> String.contains (Pattern "::$instance") s
  _ -> false

isPureCopyExpr :: PhpExpr -> Boolean
isPureCopyExpr e
  | isTotalPureCopy e = true
  | otherwise = case e of
      PhpPropertyAccess base _ -> isPureCopyExpr base
      PhpRecordAccess base _ -> isPureCopyExpr base
      _ -> false

countLocalReads :: String -> PhpExpr -> Int
countLocalReads target = go
  where
  go = case _ of
    PhpVar v -> if v == target then 1 else 0
    other -> foldl (\acc c -> acc + go c) 0 (localChildren other)

-- | True when `target` only appears in unconditionally evaluated positions of `e`.
unconditionalRead :: String -> PhpExpr -> Boolean
unconditionalRead target = go
  where
  go = case _ of
    PhpVar _ -> true
    PhpTernary c t e ->
      not (exprReadsVar target t) && not (exprReadsVar target e) && go c
    PhpMatch s cs d ->
      not (any (\c -> exprReadsVar target c.val || exprReadsVar target c.body) cs)
        && not (exprReadsVar target d)
        && go s
    PhpBinOp op a b | op == "&&" || op == "||" || op == "??" ->
      not (exprReadsVar target b) && go a
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> all go (localChildren other)

collectCapturedVars :: Array PhpExpr -> Set String
collectCapturedVars = foldl (\acc e -> Set.union acc (go e)) Set.empty
  where
  go = case _ of
    PhpFunction caps _ _ body ->
      Set.union (Set.fromFoldable (map stripRef caps)) (collectCapturedVars body)
    PhpCompactFunction caps _ _ body ->
      Set.union (Set.fromFoldable (map stripRef caps)) (collectCapturedVars body)
    other -> foldl (\acc c -> Set.union acc (go c)) Set.empty (localChildren other)

-- | Lower 1-arm statement-level `match` assignments in two common loop shapes:
-- |   a) `$v = match (subj) { k => a, default => subj }` -> `$v = subj; if ($v === k) { $v = a; }`
-- |   b) `$v = match (subj) { k => a, default => $v }`   -> `if (subj === k) { $v = a; }`
lowerSingleArmMatchStmt :: Array PhpExpr -> Array PhpExpr
lowerSingleArmMatchStmt = A.concatMap rewriteStmt
  where
  rewriteStmt = case _ of
    PhpAssign v (PhpMatch subj [ { val: k, body: a } ] (PhpVar v')) | v == v' ->
      [ PhpIf (PhpBinOp "===" subj k) [ PhpAssign v a ] [] ]
    PhpAssign v (PhpMatch subj [ { val: k, body: a } ] def)
      | def == subj
      , isPureOrderFree subj
      , not (exprReadsVar v k)
      , not (exprReadsVar v a) ->
          [ PhpAssign v subj
          , PhpIf (PhpBinOp "===" (PhpVar v) k) [ PhpAssign v a ] []
          ]
    other -> [ mapBlocks lowerSingleArmMatchStmt other ]
