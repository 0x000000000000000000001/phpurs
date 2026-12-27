-- | Tail-branch slot lowering and simple 2-arm branch folding for
-- | `Phpurs.PhpPass.BranchClean`:
-- |   1. Lower `$__tN = null; ... end_branch_N:; return $__tN;` into direct `return`s.
-- |   2. Fold non-tail `$__tN = null; if (c) { $__tN = a; goto end; } $__tN = b; end:;`
-- |      into `$__tN = (c ? a : b);`.
module Phpurs.PhpPass.BranchClean.TailBranches
  ( foldSimpleBranches
  , isBranchSlotVar
  , lowerTailBranches
  , stripDeadAfterJump
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.List (List(..))
import Data.List as List
import Data.Maybe (Maybe(..), isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (blockTerminates, containsGoto, mentionsVar, stmtTerminates)
import Phpurs.PhpAst.Traversal (mapBlocks)

-- | Drop unreachable statements after `goto`/`return`/`throw` up to the next
-- | label, and drop redundant fallthrough `goto lbl;` immediately before `lbl:`.
stripDeadAfterJump :: Array PhpExpr -> Array PhpExpr
stripDeadAfterJump stmts = A.fromFoldable (List.reverse (go false Nil 0))
  where
  len = A.length stmts
  go dead acc i
    | i >= len = acc
    | otherwise = case A.index stmts i of
        Nothing -> acc
        Just head -> case head of
          PhpLabel _ -> go false (Cons head acc) (i + 1)
          _ | dead -> go true acc (i + 1)
          PhpGoto l -> case A.index stmts (i + 1) of
            Just (PhpLabel l') | l == l' -> go false acc (i + 1)
            _ -> go true (Cons head acc) (i + 1)
          PhpReturn _ -> go true (Cons head acc) (i + 1)
          PhpThrow _ -> go true (Cons head acc) (i + 1)
          other ->
            let
              cleaned = mapBlocks stripDeadAfterJump other
            in
              go (stmtTerminates cleaned) (Cons cleaned acc) (i + 1)

-- | Lower `$__tN = null; ... end_branch_N:; return $__tN;` into direct `return`.
lowerTailBranches :: Array PhpExpr -> Array PhpExpr
lowerTailBranches stmts0 =
  let
    stmts = map (mapBlocks lowerTailBranches) stmts0
  in
    case matchTailBranchSlot stmts of
      Just { prefix, middle, tVar, endLbl } ->
        case rewriteTailSlotBlock tVar endLbl middle of
          Just middle' -> prefix <> lowerTailBranches middle'
          Nothing -> stmts
      Nothing -> stmts

type TailSlotMatch =
  { prefix :: Array PhpExpr
  , middle :: Array PhpExpr
  , tVar :: String
  , endLbl :: String
  }

matchTailBranchSlot :: Array PhpExpr -> Maybe TailSlotMatch
matchTailBranchSlot stmts = case A.unsnoc stmts of
  Just { init: init1, last: PhpReturn (PhpVar tVar) } | isBranchSlotVar tVar ->
    case A.unsnoc init1 of
      Just { init: init2, last: PhpLabel endLbl }
        | isJust (String.stripPrefix (Pattern "end_branch_") endLbl) -> do
            initIdx <- A.findLastIndex (isSlotNullInit tVar) init2
            let
              prefix = A.take initIdx init2
              middle = A.drop (initIdx + 1) init2
            if any (mentionsVar tVar) prefix || any (containsGoto endLbl) prefix then Nothing
            else Just { prefix, middle, tVar, endLbl }
      _ -> Nothing
  _ -> Nothing

isBranchSlotVar :: String -> Boolean
isBranchSlotVar v =
  isJust (String.stripPrefix (Pattern "__t") v)
    && not (isJust (String.stripPrefix (Pattern "__tco") v))

isSlotNullInit :: String -> PhpExpr -> Boolean
isSlotNullInit tVar = case _ of
  PhpAssign v PhpNull -> v == tVar
  _ -> false

-- | Rewrite all `$tVar = rhs; goto $endLbl;` (and trailing `$tVar = rhs;`) in
-- | `middle` to `return rhs;`, failing if `$tVar` is read or `$endLbl` is
-- | jumped to without a preceding assignment to `$tVar`.
rewriteTailSlotBlock :: String -> String -> Array PhpExpr -> Maybe (Array PhpExpr)
rewriteTailSlotBlock tVar endLbl stmts = do
  out <- go true [] stmts
  if blockTerminates out then Just out else Nothing
  where
  go atTail acc remaining = case A.uncons remaining of
    Nothing -> Just acc
    Just { head, tail } -> case head, A.uncons tail of
      PhpAssign v rhs, Just { head: PhpGoto l, tail: rest }
        | v == tVar && l == endLbl && not (mentionsVar tVar rhs) ->
            go atTail (A.snoc acc (PhpReturn rhs)) rest
      PhpAssign v rhs, _
        | v == tVar && not (mentionsVar tVar rhs) && isPureSlotRhs rhs
        , Just { extras, rest } <- splitTrailingSlotAssigns atTail tVar endLbl rhs tail ->
            go atTail (acc <> extras <> [ PhpReturn rhs ]) rest
      PhpAssign v rhs, Nothing
        | atTail && v == tVar && not (mentionsVar tVar rhs) ->
            Just (A.snoc acc (PhpReturn rhs))
      PhpAssign v _, _ | v == tVar -> Nothing
      PhpGoto l, _ | l == endLbl -> Nothing
      PhpIf cond t e, _ | not (mentionsVar tVar cond) -> do
        let branchAtTail = atTail && A.null tail
        t' <- go branchAtTail [] t
        e' <- if A.null e then Just [] else go branchAtTail [] e
        go atTail (A.snoc acc (PhpIf cond t' e')) tail
      other, _
        | not (mentionsVar tVar other) && not (containsGoto endLbl other) ->
            go atTail (A.snoc acc other) tail
      _, _ -> Nothing

isPureSlotRhs :: PhpExpr -> Boolean
isPureSlotRhs = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpRaw s | String.contains (Pattern "::$instance") s -> true
  PhpPropertyAccess e _ -> isPureSlotRhs e
  PhpNew _ args -> A.all isPureSlotRhs args
  _ -> false

splitTrailingSlotAssigns
  :: Boolean
  -> String
  -> String
  -> PhpExpr
  -> Array PhpExpr
  -> Maybe { extras :: Array PhpExpr, rest :: Array PhpExpr }
splitTrailingSlotAssigns atTail tVar endLbl rhs = collect []
  where
  collect acc stmts = case A.uncons stmts of
    Nothing ->
      if atTail && not (A.null acc) then Just { extras: acc, rest: [] } else Nothing
    Just { head: PhpGoto l, tail: rest } | l == endLbl && not (A.null acc) ->
      Just { extras: acc, rest }
    Just { head: stmt@(PhpAssign ov orhs), tail }
      | ov /= tVar
      , not (mentionsVar tVar orhs)
      , not (containsGoto endLbl orhs)
      , not (mentionsVar ov rhs) ->
          collect (A.snoc acc stmt) tail
    _ -> Nothing

-- | Fold simple non-tail `$__tN = null; if (c) { $__tN = a; goto end; } $__tN = b; end:;`
-- | into `$__tN = (c ? a : b);`.
foldSimpleBranches :: Array PhpExpr -> Array PhpExpr
foldSimpleBranches stmts0 = go [] (map (mapBlocks foldSimpleBranches) stmts0)
  where
  go acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case matchSimpleBranch head tail of
      Just { tVar, endLbl, cond, yesExpr, noExpr, rest }
        | not (any (containsGoto endLbl) acc) && not (any (containsGoto endLbl) rest) ->
            go (A.snoc acc (PhpAssign tVar (PhpTernary cond yesExpr noExpr))) rest
      _ -> go (A.snoc acc head) tail

matchSimpleBranch
  :: PhpExpr
  -> Array PhpExpr
  -> Maybe
       { tVar :: String
       , endLbl :: String
       , cond :: PhpExpr
       , yesExpr :: PhpExpr
       , noExpr :: PhpExpr
       , rest :: Array PhpExpr
       }
matchSimpleBranch head tail = case head of
  PhpAssign t1 PhpNull | isBranchSlotVar t1 -> do
    { head: s1, tail: r1 } <- A.uncons tail
    { head: s2, tail: r2 } <- A.uncons r1
    { head: s3, tail: rest } <- A.uncons r2
    case s1, s2, s3 of
      PhpIf cond [ PhpAssign t2 a, PhpGoto end1 ] [], PhpAssign t3 b, PhpLabel end2
        | t1 == t2 && t1 == t3 && end1 == end2
        , not (mentionsVar t1 cond) && not (mentionsVar t1 a) && not (mentionsVar t1 b)
        , not (containsGoto end1 cond) ->
            Just { tVar: t1, endLbl: end1, cond, yesExpr: a, noExpr: b, rest }
      _, _, _ -> Nothing
  _ -> Nothing
