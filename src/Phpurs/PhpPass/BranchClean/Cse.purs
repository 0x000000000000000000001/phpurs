-- | Flow-sensitive local common-subexpression elimination for repeated
-- | immutable ADT constructor property reads (`$x->value0`, `$x->value1`, ...).
module Phpurs.PhpPass.BranchClean.Cse
  ( cseBlock
  , isPureScrutinee
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)

type PropKey = Tuple String String

isPureScrutinee :: PhpExpr -> Boolean
isPureScrutinee = case _ of
  PhpVar _ -> true
  PhpPropertyAccess inner _ -> isPureScrutinee inner
  PhpRecordAccess inner _ -> isPureScrutinee inner
  _ -> false

-- | Hoist unconditionally evaluated immutable property accesses that appear at
-- | least twice before the base variable is reassigned or a label is reached.
cseBlock :: Set String -> Array PhpExpr -> Array PhpExpr
cseBlock existing0 stmts =
  if any hasPropWrite stmts then map (cseSubBlocks existing0) stmts
  else (go existing0 0 [] stmts).out
  where
  go existing cid acc remaining = case A.uncons remaining of
    Nothing -> { existing, cid, out: acc }
    Just { head, tail } ->
      let
        seg = A.cons head (takeUntilLabel tail)
        restAfter = A.drop (A.length seg - 1) tail
      in
        case findCandidate head seg of
          Just key@(Tuple base prop) ->
            let
              res = freshCseName existing cid
              cseVar = res.name
              existing' = Set.insert cseVar existing
              hoistStmt = PhpAssign cseVar (PhpPropertyAccess (PhpVar base) prop)
              seg' = substUntilMutated key (PhpVar cseVar) seg
            in
              go existing' res.nextId (A.snoc acc hoistStmt) (seg' <> restAfter)
          Nothing ->
            go existing cid (A.snoc acc (cseSubBlocks existing head)) tail

cseSubBlocks :: Set String -> PhpExpr -> PhpExpr
cseSubBlocks existing = case _ of
  PhpIf cond t e -> PhpIf cond (cseBlock existing t) (cseBlock existing e)
  PhpWhile cond body -> PhpWhile cond (cseBlock existing body)
  PhpTryCatch tryB errVar catchB ->
    PhpTryCatch (cseBlock existing tryB) errVar (cseBlock existing catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = cseBlock existing c.stmts }) cases)
      (map (cseBlock existing) mbDef)
  PhpFunction caps args ret body -> PhpFunction caps args ret (cseBlock existing body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (cseBlock existing body)
  other -> other

freshCseName :: Set String -> Int -> { name :: String, nextId :: Int }
freshCseName existing cid =
  let
    cand = "__cse_" <> show cid
  in
    if Set.member cand existing then freshCseName existing (cid + 1)
    else { name: cand, nextId: cid + 1 }

hasPropWrite :: PhpExpr -> Boolean
hasPropWrite = case _ of
  PhpAssignExpr (PhpPropertyAccess _ _) _ -> true
  PhpAssignExpr (PhpRecordAccess _ _) _ -> true
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any hasPropWrite (localChildren other)

takeUntilLabel :: Array PhpExpr -> Array PhpExpr
takeUntilLabel = A.takeWhile (not <<< hasLocalLabel)

hasLocalLabel :: PhpExpr -> Boolean
hasLocalLabel = case _ of
  PhpLabel _ -> true
  other -> any hasLocalLabel (localChildren other)

findCandidate :: PhpExpr -> Array PhpExpr -> Maybe PropKey
findCandidate firstStmt seg =
  let
    uncondKeys = collectUncondProps firstStmt
  in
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
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (localChildren other)

stmtExits :: PhpExpr -> Boolean
stmtExits = case _ of
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpGoto _ -> true
  PhpIf _ t e -> blockExits t && blockExits e
  _ -> false

blockExits :: Array PhpExpr -> Boolean
blockExits stmts = case A.last stmts of
  Just s -> stmtExits s
  Nothing -> false

countUsesUntilMutated :: PropKey -> Array PhpExpr -> Int
countUsesUntilMutated key@(Tuple base _) = (go 0)
  where
  go acc stmts = case A.uncons stmts of
    Nothing -> acc
    Just { head, tail } -> case head of
      PhpAssign v rhs ->
        let
          n = acc + countInExpr key rhs
        in
          if v == base || baseMutatedIn base rhs then n else go n tail
      PhpIf cond t e ->
        let
          n1 = acc + countInExpr key cond
        in
          if baseMutatedIn base cond || any hasLocalLabel t || any hasLocalLabel e then n1
          else
            let
              n2 = n1 + countUsesUntilMutated key t + countUsesUntilMutated key e
              tMut = any (baseMutatedIn base) t && not (blockExits t)
              eMut = any (baseMutatedIn base) e && not (blockExits e)
            in
              if tMut || eMut then n2 else go n2 tail
      PhpWhile _ _ -> acc
      PhpTryCatch _ _ _ -> acc
      PhpSwitch _ _ _ -> acc
      other ->
        let
          n = acc + countInExpr key other
        in
          if baseMutatedIn base other then n else go n tail

countInExpr :: PropKey -> PhpExpr -> Int
countInExpr (Tuple base prop) = go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) p | v == base && p == prop -> 1
    PhpFunction _ _ _ _ -> 0
    PhpCompactFunction _ _ _ _ -> 0
    other -> foldl (\acc c -> acc + go c) 0 (localChildren other)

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
              tMut = any (baseMutatedIn base) t && not (blockExits t)
              eMut = any (baseMutatedIn base) e && not (blockExits e)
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
