-- | Flow-sensitive local common-subexpression elimination for repeated
-- | immutable ADT constructor property reads (`$x->value0`, `$x->value1`, ...).
module Phpurs.PhpPass.BranchClean.Cse
  ( cseBlock
  , isPureScrutinee
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.List (List(..))
import Data.List as List
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars, blockTerminates, freshLocalName, hasLocalLabel)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (anyLocalChild, foldlLocalChildren, mapBlocks, mapChildren)

type PropKey = Tuple String String

isPureScrutinee :: PhpExpr -> Boolean
isPureScrutinee = case _ of
  PhpVar _ -> true
  PhpPropertyAccess inner _ -> isPureScrutinee inner
  PhpRecordAccess inner _ -> isPureScrutinee inner
  _ -> false

-- | Hoist unconditionally evaluated immutable property accesses that appear at
-- | least twice before the base variable is reassigned or a label is reached.
-- | Nested closures are processed separately by `BranchClean.cleanNested`.
cseBlock :: Maybe (Set String) -> Array PhpExpr -> Array PhpExpr
cseBlock existing0 stmts =
  if any hasPropWrite stmts then map (mapBlocks (cseBlock existing0)) stmts
  else cseSegments existing0 stmts

-- | Partition `stmts` once at label-bearing statements so each statement only
-- | scans up to the next label without repeatedly calling `hasLocalLabel`.
-- | Computes `allMentionedVars` lazily on the first hoist so blocks without CSE
-- | candidates pay zero `Set` allocation.
cseSegments :: Maybe (Set String) -> Array PhpExpr -> Array PhpExpr
cseSegments existing0 stmts = A.fromFoldable (List.reverse (go existing0 Nil 0))
  where
  len = A.length stmts
  lblFlags = map hasLocalLabel stmts
  nextLabelFrom i = case A.findIndex identity (A.slice (i + 1) len lblFlags) of
    Just rel -> i + 1 + rel
    Nothing -> len
  ensureExisting = case _ of
    Just s -> s
    Nothing -> allMentionedVars stmts
  go existing acc i
    | i >= len = acc
    | otherwise = case A.index stmts i of
        Nothing -> acc
        Just head ->
          let
            uncondKeys = collectUncondProps head
          in
            if A.null uncondKeys then
              go existing (Cons (mapBlocks (cseSegments existing) head) acc) (i + 1)
            else
              let
                segEnd = nextLabelFrom i
                seg = A.slice i segEnd stmts
              in
                case findCandidateWith uncondKeys seg of
                  Just key@(Tuple base prop) ->
                    let
                      used0 = ensureExisting existing
                      cseVar = freshLocalName used0 "__cse_"
                      existing' = Set.insert cseVar used0
                      hoistStmt = PhpAssign cseVar (PhpPropertyAccess (PhpVar base) prop)
                      seg' = substUntilMutated key (PhpVar cseVar) seg
                      -- Re-process the rewritten segment, then continue at `segEnd`.
                      segOut = cseSegmentLoop existing' seg'
                    in
                      go (Just segOut.existing) (foldl (flip Cons) (Cons hoistStmt acc) segOut.out)
                        segEnd
                  Nothing ->
                    go existing (Cons (mapBlocks (cseSegments existing) head) acc) (i + 1)

cseSegmentLoop :: Set String -> Array PhpExpr -> { existing :: Set String, out :: Array PhpExpr }
cseSegmentLoop existing0 seg0 =
  let
    res = go existing0 Nil seg0
  in
    { existing: res.existing, out: A.fromFoldable (List.reverse res.rev) }
  where
  go existing acc remaining = case A.uncons remaining of
    Nothing -> { existing, rev: acc }
    Just { head, tail } ->
      let
        uncondKeys = collectUncondProps head
      in
        if A.null uncondKeys then
          go existing (Cons (mapBlocks (cseSegments (Just existing)) head) acc) tail
        else case findCandidateWith uncondKeys remaining of
          Just key@(Tuple base prop) ->
            let
              cseVar = freshLocalName existing "__cse_"
              existing' = Set.insert cseVar existing
              hoistStmt = PhpAssign cseVar (PhpPropertyAccess (PhpVar base) prop)
              rem' = substUntilMutated key (PhpVar cseVar) remaining
            in
              go existing' (Cons hoistStmt acc) rem'
          Nothing ->
            go existing (Cons (mapBlocks (cseSegments (Just existing)) head) acc) tail

hasPropWrite :: PhpExpr -> Boolean
hasPropWrite = case _ of
  PhpAssignExpr (PhpPropertyAccess _ _) _ -> true
  PhpAssignExpr (PhpRecordAccess _ _) _ -> true
  other -> anyLocalChild hasPropWrite other

findCandidateWith :: Array PropKey -> Array PhpExpr -> Maybe PropKey
findCandidateWith uncondKeys seg =
  A.find (\key -> countUsesUntilMutated key seg >= 2) uncondKeys

-- | Collect immutable `PhpPropertyAccess (PhpVar base) prop` expressions that
-- | are guaranteed to evaluate on entry to `stmt` (before any branch or
-- | short-circuit RHS).
collectUncondProps :: PhpExpr -> Array PropKey
collectUncondProps = case _ of
  PhpIf cond _ _ -> uncondInExpr cond
  PhpAssign _ rhs -> uncondInExpr rhs
  PhpReturn rhs -> uncondInExpr rhs
  PhpSwitch subj _ _ -> uncondInExpr subj
  PhpWhile _ _ -> []
  PhpLabel _ -> []
  other -> uncondInExpr other

uncondInExpr :: PhpExpr -> Array PropKey
uncondInExpr = case _ of
  -- Exclude mutable `Ref`/`STRef` box field `->value`, which may be mutated across calls.
  PhpPropertyAccess (PhpVar base) prop | prop /= "value" -> [ Tuple base prop ]
  PhpPropertyAccess inner _ -> uncondInExpr inner
  PhpRecordAccess inner _ -> uncondInExpr inner
  PhpInstanceOf inner _ -> uncondInExpr inner
  PhpUnaryOp _ inner -> uncondInExpr inner
  PhpBinOp op a b
    | op == "&&" || op == "||" || op == "??" -> uncondInExpr a
    | otherwise -> uncondInExpr a <> uncondInExpr b
  PhpTernary c _ _ -> uncondInExpr c
  PhpMatch subj _ _ -> uncondInExpr subj
  PhpNew _ args -> A.concatMap uncondInExpr args
  PhpArray xs -> A.concatMap uncondInExpr xs
  PhpAssocArray xs -> A.concatMap (uncondInExpr <<< _.value) xs
  PhpCall fn args -> uncondInExpr fn <> A.concatMap uncondInExpr args
  PhpDirectCall _ args -> A.concatMap uncondInExpr args
  PhpNamedCall _ args -> A.concatMap uncondInExpr args
  PhpArrayIndex arr idx -> uncondInExpr arr <> uncondInExpr idx
  _ -> []

baseMutatedIn :: String -> PhpExpr -> Boolean
baseMutatedIn base = go
  where
  rawPat = Pattern ("$" <> safeName base)
  go = case _ of
    PhpAssign v rhs -> v == base || go rhs
    PhpUnset v -> v == base || v == safeName base
    PhpRaw s -> String.contains rawPat s
    PhpAssignExpr (PhpVar v) rhs -> v == base || go rhs
    other -> anyLocalChild go other

countUsesUntilMutated :: PropKey -> Array PhpExpr -> Int
countUsesUntilMutated key@(Tuple base _) = go 0
  where
  go acc stmts
    | acc >= 2 = acc
    | otherwise = case A.uncons stmts of
        Nothing -> acc
        Just { head, tail } -> case head of
          PhpAssign v rhs ->
            let
              n = acc + countInExpr key rhs
            in
              if n >= 2 || v == base || baseMutatedIn base rhs then n else go n tail
          PhpIf cond t e ->
            let
              n1 = acc + countInExpr key cond
            in
              if n1 >= 2 || baseMutatedIn base cond || any hasLocalLabel t || any hasLocalLabel e then
                n1
              else
                let
                  n2 = n1 + countUsesUntilMutated key t + countUsesUntilMutated key e
                  tMut = any (baseMutatedIn base) t && not (blockTerminates t)
                  eMut = any (baseMutatedIn base) e && not (blockTerminates e)
                in
                  if n2 >= 2 || tMut || eMut then n2 else go n2 tail
          PhpWhile _ _ -> acc
          PhpTryCatch _ _ _ -> acc
          PhpSwitch _ _ _ -> acc
          other ->
            let
              n = acc + countInExpr key other
            in
              if n >= 2 || baseMutatedIn base other then n else go n tail

countInExpr :: PropKey -> PhpExpr -> Int
countInExpr (Tuple base prop) = go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) p | v == base && p == prop -> 1
    other -> foldlLocalChildren (\acc c -> acc + go c) 0 other

substUntilMutated :: PropKey -> PhpExpr -> Array PhpExpr -> Array PhpExpr
substUntilMutated key@(Tuple base _) rep = go []
  where
  go acc stmts = case A.uncons stmts of
    Nothing -> acc
    Just { head, tail } -> case head of
      PhpAssign v rhs ->
        let
          stmt' = PhpAssign v (substInExpr key rep rhs)
        in
          if v == base || baseMutatedIn base rhs then A.snoc acc stmt' <> tail
          else go (A.snoc acc stmt') tail
      PhpIf cond t e ->
        let
          cond' = substInExpr key rep cond
        in
          if baseMutatedIn base cond || any hasLocalLabel t || any hasLocalLabel e then
            A.snoc acc (PhpIf cond' t e) <> tail
          else
            let
              t' = substUntilMutated key rep t
              e' = substUntilMutated key rep e
              tMut = any (baseMutatedIn base) t && not (blockTerminates t)
              eMut = any (baseMutatedIn base) e && not (blockTerminates e)
              stmt' = PhpIf cond' t' e'
            in
              if tMut || eMut then A.snoc acc stmt' <> tail
              else go (A.snoc acc stmt') tail
      PhpWhile _ _ -> A.snoc acc head <> tail
      PhpTryCatch _ _ _ -> A.snoc acc head <> tail
      PhpSwitch _ _ _ -> A.snoc acc head <> tail
      other ->
        let
          stmt' = substInExpr key rep other
        in
          if baseMutatedIn base other then A.snoc acc stmt' <> tail
          else go (A.snoc acc stmt') tail

substInExpr :: PropKey -> PhpExpr -> PhpExpr -> PhpExpr
substInExpr (Tuple base prop) rep = go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) p | v == base && p == prop -> rep
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren go other
