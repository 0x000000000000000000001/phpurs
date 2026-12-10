-- | General PHP-AST control-flow and branch cleanup:
-- |   1. Dead statements after unconditional `goto`/`return`/`throw`
-- |   2. Tail-branch slot elimination (`$__tN = null; ... return $__tN;` -> direct `return`)
-- |   3. Simple 2-arm branch slot folding into ternary / `if-else`
-- |   4. Hot-arm reordering for mutually-exclusive closed-ADT `instanceof` chains
-- |   5. Acyclic TCO parameter-staging temp elimination
-- |   6. Local repeated immutable property-access CSE
-- |   7. Unused label removal (including non-TCO `tco_loop_*:` labels)
module Phpurs.PhpPass.BranchClean
  ( optimize
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.BranchClean.AdtDispatch (armHotScore, foldTrichotomy, lowerAdtSwitches)
import Phpurs.PhpPass.BranchClean.CopyCompact
  ( compactTerminalCopies
  , elimDeadTcoEntryCopies
  , lowerSingleArmMatchStmt
  )
import Phpurs.PhpPass.BranchClean.Cse (cseBlock, isPureScrutinee)
import Phpurs.PhpPass.BranchClean.Refine (refineKnownTags)
import Phpurs.PhpPass.BranchClean.SnocCow (lowerSnocCow)
import Phpurs.PhpPass.BranchClean.TcoTemps (ClosedAdtMap, elimTcoTemps)
import Phpurs.PhpPass.StArrayHoist.Analyze (allMentionedVars)

optimize :: ClosedAdtMap -> PhpFile -> PhpFile
optimize closedAdts file =
  let
    allowSnocCow = file.namespace /= [ "Data", "Array" ]
  in
    file { decls = map (cleanDecl closedAdts allowSnocCow) file.decls }

cleanDecl :: ClosedAdtMap -> Boolean -> PhpDecl -> PhpDecl
cleanDecl closedAdts allowSnocCow decl =
  decl { expression = cleanTopExpr closedAdts allowSnocCow decl.expression }

refParamSet :: Array { name :: String, type_ :: String } -> Set String
refParamSet args =
  Set.fromFoldable (A.mapMaybe (\a -> if a.type_ == "&" then Just a.name else Nothing) args)

cleanTopExpr :: ClosedAdtMap -> Boolean -> PhpExpr -> PhpExpr
cleanTopExpr closedAdts allowSnocCow = case _ of
  PhpNativeFunction name args ret body ->
    PhpNativeFunction name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpPrivateFunction name args ret body ->
    PhpPrivateFunction name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpUncurriedFunction name args ret body ->
    PhpUncurriedFunction name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpCompactLoop name args ret body ->
    PhpCompactLoop name args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpGlobalAssign name rhs -> PhpGlobalAssign name (cleanNested closedAdts allowSnocCow rhs)
  other -> cleanNested closedAdts allowSnocCow other

cleanNested :: ClosedAdtMap -> Boolean -> PhpExpr -> PhpExpr
cleanNested closedAdts allowSnocCow = case _ of
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (cleanBody closedAdts allowSnocCow (refParamSet args) body)
  other -> mapChildren (cleanNested closedAdts allowSnocCow) other

cleanBody :: ClosedAdtMap -> Boolean -> Set String -> Array PhpExpr -> Array PhpExpr
cleanBody closedAdts allowSnocCow refParams stmts0 =
  let
    step s =
      stripUnusedLabels
        ( foldTrichotomy
            ( foldSimpleBranches
                ( stripDeadAfterJump
                    ( refineKnownTags closedAdts
                        (reorderHotTagChains closedAdts (lowerTailBranches (stripDeadAfterJump s)))
                    )
                )
            )
        )
    pass1 = step (map (cleanNested closedAdts allowSnocCow) stmts0)
    pass2 = step pass1
    noTemps = elimTcoTemps pass2
    matchLowered = lowerSingleArmMatchStmt noTemps
    snocDone = if allowSnocCow then lowerSnocCow refParams matchLowered else matchLowered
    switched = lowerAdtSwitches snocDone
    withCse = cseBlock (allMentionedVars switched) switched
    noLabels = stripUnusedLabels withCse
  in
    compactTerminalCopies refParams (elimDeadTcoEntryCopies noLabels)

-- | 1. Drop unreachable statements after `goto`/`return`/`throw` up to the next
-- | label, and drop redundant fallthrough `goto lbl;` immediately before `lbl:`.
stripDeadAfterJump :: Array PhpExpr -> Array PhpExpr
stripDeadAfterJump = go false []
  where
  go dead acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case head of
      PhpLabel _ -> go false (A.snoc acc head) tail
      _ | dead -> go true acc tail
      PhpGoto l -> case A.head tail of
        Just (PhpLabel l') | l == l' -> go false acc tail
        _ -> go true (A.snoc acc head) tail
      PhpReturn _ -> go true (A.snoc acc head) tail
      PhpThrow _ -> go true (A.snoc acc head) tail
      other ->
        let
          cleaned = mapSubBlocks stripDeadAfterJump other
        in
          go (stmtTerminates cleaned) (A.snoc acc cleaned) tail

stmtTerminates :: PhpExpr -> Boolean
stmtTerminates = case _ of
  PhpGoto _ -> true
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpIf _ t e -> blockTerminates t && blockTerminates e
  _ -> false

blockTerminates :: Array PhpExpr -> Boolean
blockTerminates stmts = case A.last stmts of
  Just s -> stmtTerminates s
  Nothing -> false

mapSubBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapSubBlocks f = case _ of
  PhpIf cond t e -> PhpIf cond (f t) (f e)
  PhpWhile cond body -> PhpWhile cond (f body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (f tryB) errVar (f catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = f c.stmts }) cases) (map f mbDef)
  other -> other

-- | 2. Lower `$__tN = null; ... end_branch_N:; return $__tN;` into direct `return`.
lowerTailBranches :: Array PhpExpr -> Array PhpExpr
lowerTailBranches stmts0 =
  let
    stmts = map (mapSubBlocks lowerTailBranches) stmts0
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
            if any (mentionsVar tVar) prefix || any (hasGotoLbl endLbl) prefix then Nothing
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
        | not (mentionsVar tVar other) && not (hasGotoLbl endLbl other) ->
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
      , not (hasGotoLbl endLbl orhs)
      , not (mentionsVar ov rhs) ->
          collect (A.snoc acc stmt) tail
    _ -> Nothing

-- | 3. Fold simple non-tail `$__tN = null; if (c) { $__tN = a; goto end; } $__tN = b; end:;`
-- | into `$__tN = (c ? a : b);`.
foldSimpleBranches :: Array PhpExpr -> Array PhpExpr
foldSimpleBranches stmts0 = go [] (map (mapSubBlocks foldSimpleBranches) stmts0)
  where
  go acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case matchSimpleBranch head tail of
      Just { tVar, endLbl, cond, yesExpr, noExpr, rest }
        | not (any (hasGotoLbl endLbl) acc) && not (any (hasGotoLbl endLbl) rest) ->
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
        , not (hasGotoLbl end1 cond) ->
            Just { tVar: t1, endLbl: end1, cond, yesExpr: a, noExpr: b, rest }
      _, _, _ -> Nothing
  _ -> Nothing

-- | 4. Reorder mutually-exclusive closed-ADT `instanceof` chains so TCO
-- | back-edge arms execute before loop-exiting base cases, preserving exact
-- | failure semantics on every possible PHP value.
reorderHotTagChains :: ClosedAdtMap -> Array PhpExpr -> Array PhpExpr
reorderHotTagChains closedAdts stmts0 =
  go [] (map (mapSubBlocks (reorderHotTagChains closedAdts)) stmts0)
  where
  go acc remaining = case A.uncons remaining of
    Nothing -> acc
    Just { head, tail } -> case matchTagChain closedAdts remaining of
      Just { scrut, arms, rest } ->
        let
          tier2 = A.filter (\a -> armHotScore scrut a == 2) arms
          tier1 = A.filter (\a -> armHotScore scrut a == 1) arms
          tier0 = A.filter (\a -> armHotScore scrut a == 0) arms
          reordered = tier2 <> tier1 <> tier0
        in
          go (acc <> reordered) rest
      Nothing -> go (A.snoc acc head) tail

matchTagChain
  :: ClosedAdtMap
  -> Array PhpExpr
  -> Maybe { scrut :: PhpExpr, arms :: Array PhpExpr, rest :: Array PhpExpr }
matchTagChain closedAdts stmts = case A.head stmts of
  Just (PhpIf (PhpInstanceOf scrut firstCls) firstBody [])
    | isPureScrutinee scrut && blockTerminates firstBody -> do
        family <- Map.lookup firstCls closedAdts
        let res = collectTagChain scrut family [] Set.empty stmts
        if A.length res.arms >= 2 then Just { scrut, arms: res.arms, rest: res.rest } else Nothing
  _ -> Nothing

collectTagChain
  :: PhpExpr
  -> Set String
  -> Array PhpExpr
  -> Set String
  -> Array PhpExpr
  -> { arms :: Array PhpExpr, rest :: Array PhpExpr }
collectTagChain scrut family acc seen remaining = case A.uncons remaining of
  Just { head: stmt@(PhpIf (PhpInstanceOf s cls) body []), tail }
    | s == scrut && Set.member cls family && not (Set.member cls seen) && blockTerminates body ->
        collectTagChain scrut family (A.snoc acc stmt) (Set.insert cls seen) tail
  _ -> { arms: acc, rest: remaining }

-- | 7. Drop any `PhpLabel` not targeted by any `PhpGoto` in the current function.
stripUnusedLabels :: Array PhpExpr -> Array PhpExpr
stripUnusedLabels stmts =
  let
    used = collectUsedGotos stmts
  in
    filterLabels used stmts

collectUsedGotos :: Array PhpExpr -> Set String
collectUsedGotos = foldl go Set.empty
  where
  go acc = case _ of
    PhpGoto l -> Set.insert l acc
    other -> foldl go acc (localChildren other)

filterLabels :: Set String -> Array PhpExpr -> Array PhpExpr
filterLabels used = A.mapMaybe keep
  where
  keep = case _ of
    PhpLabel l | not (Set.member l used) -> Nothing
    other -> Just (mapSubBlocks (filterLabels used) other)

mentionsVar :: String -> PhpExpr -> Boolean
mentionsVar target = go
  where
  rawPat = Pattern ("$" <> safeName target)
  go = case _ of
    PhpVar v -> v == target
    PhpAssign v rhs -> v == target || go rhs
    PhpUnset v -> v == target || v == safeName target
    PhpRaw s -> String.contains rawPat s
    PhpFunction caps _ _ body -> A.elem target caps || any go body
    PhpCompactFunction caps _ _ body -> A.elem target caps || any go body
    other -> any go (localChildren other)

hasGotoLbl :: String -> PhpExpr -> Boolean
hasGotoLbl lbl = go
  where
  go = case _ of
    PhpGoto l -> l == lbl
    other -> any go (localChildren other)
