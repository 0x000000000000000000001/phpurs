-- | General PHP-AST copy compaction and 1-arm `match` statement lowering:
-- |   1. Dead `__tco_var_*` entry round-trip elimination after unused TCO label removal.
-- |   2. Single-use pure copy compaction into terminal `return` statements.
-- |   3. Statement-level 1-arm `match` lowering for identity-default and self-assign shapes.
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
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.BranchClean.TcoTemps (exprReadsVar, isPureOrderFree)

-- | 1. Drop dead `$__tco_var_* = $p; ...; $p = $__tco_var_*;` round-trips left
-- | behind when `stripUnusedLabels` deletes an unused `tco_loop_*:` label.
elimDeadTcoEntryCopies :: Array PhpExpr -> Array PhpExpr
elimDeadTcoEntryCopies stmts = go 0 stmts
  where
  n = A.length stmts
  go i cur
    | i + 1 >= n = cur
    | otherwise = case matchRoundTrip i cur of
        Just k ->
          let
            after = A.drop (i + 2 * k) cur
            temps = A.mapMaybe tempOf (A.slice i (i + k) cur)
          in
            if any (\t -> any (exprReadsVar t) after) temps then cur
            else A.take i cur <> after
        Nothing -> cur

  tempOf = case _ of
    PhpAssign t (PhpVar _) -> Just t
    _ -> Nothing

  matchRoundTrip start xs =
    let
      maxK = (A.length xs - start) / 2
      findK k
        | k <= 0 = Nothing
        | otherwise =
            let
              saves = A.slice start (start + k) xs
              restores = A.slice (start + k) (start + 2 * k) xs
              okPair (PhpAssign t (PhpVar p)) (PhpAssign p' (PhpVar t')) =
                isJust (String.stripPrefix (Pattern "__tco_var_") t) && t == t' && p == p' && t /= p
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

-- | 2. Compact single-use pure copy assignments immediately preceding `return`,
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
    recursed = map (mapSubBlocks (compactBlock captured)) stmts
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
    PhpFunction _ _ _ _ -> 0
    PhpCompactFunction _ _ _ _ -> 0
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

substLocalVar :: String -> PhpExpr -> PhpExpr -> PhpExpr
substLocalVar target repl = go
  where
  go = case _ of
    PhpVar v | v == target -> repl
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren go other

collectCapturedVars :: Array PhpExpr -> Set String
collectCapturedVars = foldl (\acc e -> Set.union acc (go e)) Set.empty
  where
  go = case _ of
    PhpFunction caps _ _ body ->
      Set.union (capSet caps) (collectCapturedVars body)
    PhpCompactFunction caps _ _ body ->
      Set.union (capSet caps) (collectCapturedVars body)
    other -> foldl (\acc c -> Set.union acc (go c)) Set.empty (localChildren other)
  capSet caps = Set.fromFoldable $ map
    (\c -> if String.take 1 c == "&" then String.drop 1 c else c)
    caps

-- | 3. Lower 1-arm statement-level `match` assignments in two common loop shapes:
-- |    a) `$v = match (subj) { k => a, default => subj }` -> `$v = subj; if ($v === k) { $v = a; }`
-- |    b) `$v = match (subj) { k => a, default => $v }`   -> `if (subj === k) { $v = a; }`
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
    other -> [ mapSubBlocks lowerSingleArmMatchStmt other ]

mapSubBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapSubBlocks f = case _ of
  PhpIf cond t e -> PhpIf cond (f t) (f e)
  PhpWhile cond body -> PhpWhile cond (f body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (f tryB) errVar (f catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = f c.stmts }) cases) (map f mbDef)
  other -> other
