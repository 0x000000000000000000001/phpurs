-- | Null-coalesce normalization and temporary-variable forwarding for
-- | `Phpurs.PhpPass.StArrayHoist`.
module Phpurs.PhpPass.StArrayHoist.Fold
  ( foldStmts
  , isPureScalarExpr
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.List (List(..))
import Data.List as List
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.CodeUnits as CU
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis
  ( allMentionedVars
  , hasLocalLabel
  , isSafePurePhpBuiltin
  , mentionsVar
  , stripRef
  , substLocalVar
  )
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (anyLocalChild, foldlLocalChildren, mapChildren)

type UseInfo =
  { count :: Int
  , inLoop :: Boolean
  , unsafe :: Boolean
  }

-- | Recognize short-lived compiler temporaries eligible for alias/single-use
-- | forwarding: `EffectDirect` (`__ed_`, `__ed2_`), `STArrayOps` (`__st_*`),
-- | and `ArrayCallbacks` (`__ai_*`).
isTempCopyVar :: String -> Boolean
isTempCopyVar name = case CU.take 4 name of
  "__ed" ->
    isJust (String.stripPrefix (Pattern "__ed_") name)
      || isJust (String.stripPrefix (Pattern "__ed2_") name)
  "__st" ->
    isJust (String.stripPrefix (Pattern "__st_a_") name)
      || isJust (String.stripPrefix (Pattern "__st_i_") name)
      || isJust (String.stripPrefix (Pattern "__st_v_") name)
  "__ai" ->
    isJust (String.stripPrefix (Pattern "__ai_xs_") name)
      || isJust (String.stripPrefix (Pattern "__ai_i_") name)
      || isJust (String.stripPrefix (Pattern "__ai_v_") name)
  _ -> false

pureScalarOps :: Set String
pureScalarOps = Set.fromFoldable
  [ "+", "-", "*", "&", "|", "^", "<<", ">>", "===", "!==", "<", "<=", ">", ">=", "&&", "||", "." ]

isPureUnaryOp :: String -> Boolean
isPureUnaryOp op = op == "!" || op == "-" || op == "~" || op == "(int)" || op == "(float)"

-- | Pure, non-throwing scalar expressions that read no mutable memory.
isPureScalarExpr :: PhpExpr -> Boolean
isPureScalarExpr = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpBinOp op a b -> Set.member op pureScalarOps && isPureScalarExpr a && isPureScalarExpr b
  PhpUnaryOp op e -> isPureUnaryOp op && isPureScalarExpr e
  PhpTernary c t e -> isPureScalarExpr c && isPureScalarExpr t && isPureScalarExpr e
  _ -> false

type OuterScope =
  { vars :: Set String
  , raws :: Array String
  }

emptyScope :: OuterScope
emptyScope = { vars: Set.empty, raws: [] }

mergeScope :: OuterScope -> OuterScope -> OuterScope
mergeScope a b = { vars: Set.union a.vars b.vars, raws: a.raws <> b.raws }

stmtScope :: Array PhpExpr -> OuterScope
stmtScope stmts = { vars: allMentionedVars stmts, raws: collectRaws stmts }

collectRaws :: Array PhpExpr -> Array String
collectRaws = foldl go []
  where
  go acc = case _ of
    PhpRaw s -> A.snoc acc s
    other -> foldlLocalChildren go acc other

inScope :: String -> OuterScope -> Boolean
inScope name scope =
  Set.member name scope.vars
    || any (String.contains (Pattern ("$" <> safeName name))) scope.raws

-- | Simplify null-coalescing ternaries and forward single-use or alias temps.
foldStmts :: Array PhpExpr -> Array PhpExpr
foldStmts = foldBlock emptyScope

foldBlock :: OuterScope -> Array PhpExpr -> Array PhpExpr
foldBlock outer stmts =
  let
    forwarded = forwardTemps outer (map normalizeScalarExpr stmts)
  in
    foldNestedBlocks outer forwarded

-- | Normalize pure expression-level null-coalescing ternaries without entering
-- | nested statement forwarding (handled top-down with liveness in `foldBlock`).
normalizeScalarExpr :: PhpExpr -> PhpExpr
normalizeScalarExpr expr = case mapChildren normalizeScalarExpr expr of
  PhpTernary (PhpBinOp "===" (PhpVar v1) PhpNull) def (PhpVar v2) | v1 == v2 ->
    PhpBinOp "??" (PhpVar v1) def
  PhpTernary (PhpBinOp "!==" (PhpVar v1) PhpNull) (PhpVar v2) def | v1 == v2 ->
    PhpBinOp "??" (PhpVar v1) def
  PhpMatch (PhpVar v1) [ { val: PhpNull, body: def } ] (PhpVar v2) | v1 == v2 ->
    PhpBinOp "??" (PhpVar v1) def
  PhpBinOp "??" (PhpBinOp "??" inner PhpNull) def ->
    PhpBinOp "??" inner def
  other -> other

hasTempCopyAssign :: Array PhpExpr -> Boolean
hasTempCopyAssign = A.any case _ of
  PhpAssign tmp _ -> isTempCopyVar tmp
  _ -> false

forwardTemps :: OuterScope -> Array PhpExpr -> Array PhpExpr
forwardTemps outer stmts
  | not (hasTempCopyAssign stmts) = stmts
  | otherwise = A.fromFoldable (List.reverse (go emptyScope Nil 0 stmts))
      where
      go beforeScope acc i cur = case A.index cur i of
        Nothing -> acc
        Just head -> case head of
          PhpAssign tmp rhs
            | isTempCopyVar tmp
            , not (inScope tmp outer)
            , not (inScope tmp beforeScope)
            , not (mentionsVar tmp rhs) ->
                let
                  tail = A.drop (i + 1) cur
                in
                  case tryFoldHead head tail of
                    Just tail' -> go beforeScope acc 0 tail'
                    Nothing -> go (mergeScope beforeScope (stmtScope [ head ])) (Cons head acc)
                      (i + 1)
                      cur
          _ -> go (mergeScope beforeScope (stmtScope [ head ])) (Cons head acc) (i + 1) cur

foldNestedBlocks :: OuterScope -> Array PhpExpr -> Array PhpExpr
foldNestedBlocks outer stmts
  | not (A.any hasNestedBlock stmts) = stmts
  | otherwise =
      let
        scopes = map (\s -> stmtScope [ s ]) stmts
        pref = exclusivePrefixScopes scopes
        suff = exclusiveSuffixScopes scopes
      in
        A.mapWithIndex
          ( \i stmt ->
              if hasNestedBlock stmt then
                let
                  sib = mergeScope outer
                    ( mergeScope
                        (fromMaybe emptyScope (A.index pref i))
                        (fromMaybe emptyScope (A.index suff i))
                    )
                in
                  foldStmtNested sib stmt
              else stmt
          )
          stmts

exclusivePrefixScopes :: Array OuterScope -> Array OuterScope
exclusivePrefixScopes scopes =
  ( foldl (\acc s -> { out: A.snoc acc.out acc.cur, cur: mergeScope acc.cur s })
      { out: [], cur: emptyScope }
      scopes
  ).out

exclusiveSuffixScopes :: Array OuterScope -> Array OuterScope
exclusiveSuffixScopes scopes =
  A.reverse (exclusivePrefixScopes (A.reverse scopes))

hasNestedBlock :: PhpExpr -> Boolean
hasNestedBlock = case _ of
  PhpIf _ _ _ -> true
  PhpWhile _ _ -> true
  PhpTryCatch _ _ _ -> true
  PhpSwitch _ _ _ -> true
  PhpFunction _ _ _ _ -> true
  PhpCompactFunction _ _ _ _ -> true
  other -> anyLocalChild hasNestedBlock other

closureOuterScope :: Array String -> Array { name :: String, type_ :: String } -> OuterScope
closureOuterScope caps args =
  { vars: Set.fromFoldable (map stripRef caps <> map _.name args), raws: [] }

foldClosuresInExpr :: PhpExpr -> PhpExpr
foldClosuresInExpr = case _ of
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (foldBlock (closureOuterScope caps args) body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (foldBlock (closureOuterScope caps args) body)
  other -> mapChildren foldClosuresInExpr other

foldStmtNested :: OuterScope -> PhpExpr -> PhpExpr
foldStmtNested sib = case _ of
  PhpIf cond t e ->
    let
      condSc = stmtScope [ cond ]
      tSc = stmtScope t
      eSc = stmtScope e
      t' = foldBlock (mergeScope sib (mergeScope condSc eSc)) t
      e' = foldBlock (mergeScope sib (mergeScope condSc tSc)) e
    in
      PhpIf (foldClosuresInExpr cond) t' e'
  PhpWhile cond body ->
    let
      condSc = stmtScope [ cond ]
    in
      PhpWhile (foldClosuresInExpr cond) (foldBlock (mergeScope sib condSc) body)
  PhpTryCatch tryB errVar catchB ->
    let
      errSc = { vars: Set.singleton errVar, raws: [] }
      trySc = stmtScope tryB
      catchSc = stmtScope catchB
      tryB' = foldBlock (mergeScope sib (mergeScope errSc catchSc)) tryB
      catchB' = foldBlock (mergeScope sib (mergeScope errSc trySc)) catchB
    in
      PhpTryCatch tryB' errVar catchB'
  PhpSwitch subj cases mbDef -> foldSwitchNested sib subj cases mbDef
  other -> foldClosuresInExpr other

foldSwitchNested
  :: OuterScope
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> PhpExpr
foldSwitchNested sib subj cases mbDef =
  let
    subjSc = stmtScope [ subj ]
    defSc = case mbDef of
      Nothing -> emptyScope
      Just d -> stmtScope d
    caseScopes = map (\c -> mergeScope (stmtScope c.matchCases) (stmtScope c.stmts)) cases
    pref = exclusivePrefixScopes caseScopes
    suff = exclusiveSuffixScopes caseScopes
    cases' = A.mapWithIndex
      ( \k c ->
          let
            otherCases = mergeScope
              (fromMaybe emptyScope (A.index pref k))
              (fromMaybe emptyScope (A.index suff k))
            caseOuter = mergeScope sib
              ( mergeScope subjSc
                  (mergeScope defSc (mergeScope (stmtScope c.matchCases) otherCases))
              )
          in
            { matchCases: map foldClosuresInExpr c.matchCases
            , stmts: foldBlock caseOuter c.stmts
            }
      )
      cases
    allCasesSc = foldl mergeScope emptyScope caseScopes
    mbDef' = map (foldBlock (mergeScope sib (mergeScope subjSc allCasesSc))) mbDef
  in
    PhpSwitch (foldClosuresInExpr subj) cases' mbDef'

tryFoldHead :: PhpExpr -> Array PhpExpr -> Maybe (Array PhpExpr)
tryFoldHead head tail = case head of
  PhpAssign tmp (PhpVar src) | isTempCopyVar tmp && tmp /= src ->
    tryFoldAlias tmp src tail
  PhpAssign tmp (PhpBinOp "??" inner PhpNull) | isTempCopyVar tmp ->
    tryFoldNullableCoalesce tmp inner tail
  PhpAssign tmp rhs | isTempCopyVar tmp && isPureScalarExpr rhs ->
    tryFoldPureSingle tmp rhs tail
  _ -> Nothing

splitAtFirstLabel :: Array PhpExpr -> Tuple (Array PhpExpr) (Array PhpExpr)
splitAtFirstLabel stmts = case A.findIndex hasLocalLabel stmts of
  Nothing -> Tuple stmts []
  Just idx -> Tuple (A.take idx stmts) (A.drop idx stmts)

tryFoldAlias :: String -> String -> Array PhpExpr -> Maybe (Array PhpExpr)
tryFoldAlias tmp src tail =
  let
    Tuple prefix suffix = splitAtFirstLabel tail
    info = scanVarUsesInStmts tmp prefix
  in
    if any (mentionsVar tmp) suffix || info.unsafe then Nothing
    else if info.count == 0 then Just tail
    else case A.findLastIndex (mentionsVar tmp) prefix of
      Nothing -> Nothing
      Just lastIdx ->
        let
          span = A.take (lastIdx + 1) prefix
        in
          if any (varMutatedInExpr src) span then Nothing
          else
            let
              span' = map (normalizeScalarExpr <<< substLocalVar tmp (PhpVar src)) span
            in
              Just (span' <> A.drop (lastIdx + 1) prefix <> suffix)

tryFoldNullableCoalesce :: String -> PhpExpr -> Array PhpExpr -> Maybe (Array PhpExpr)
tryFoldNullableCoalesce tmp inner tail = case A.uncons tail of
  Just { head: nextStmt, tail: rest } | not (any (mentionsVar tmp) rest) -> case nextStmt of
    PhpAssign dst (PhpBinOp "??" (PhpVar v) def)
      | v == tmp && not (mentionsVar tmp def) ->
          Just (A.cons (PhpAssign dst (PhpBinOp "??" inner def)) rest)
    PhpReturn (PhpBinOp "??" (PhpVar v) def)
      | v == tmp && not (mentionsVar tmp def) ->
          Just (A.cons (PhpReturn (PhpBinOp "??" inner def)) rest)
    _ -> Nothing
  _ -> Nothing

tryFoldPureSingle :: String -> PhpExpr -> Array PhpExpr -> Maybe (Array PhpExpr)
tryFoldPureSingle tmp rhs tail =
  let
    Tuple prefix suffix = splitAtFirstLabel tail
    info = scanVarUsesInStmts tmp prefix
  in
    if any (mentionsVar tmp) suffix || info.unsafe || info.inLoop then Nothing
    else if info.count == 0 then Just tail
    else if info.count /= 1 then Nothing
    else case A.findIndex (mentionsVar tmp) prefix of
      Nothing -> Nothing
      Just useIdx ->
        let
          fvs = Set.toUnfoldable (allMentionedVars [ rhs ]) :: Array String
          before = A.take useIdx prefix
          mutatedBefore = any (\s -> any (\fv -> varMutatedInExpr fv s) fvs) before
        in
          case A.index prefix useIdx of
            Just useStmt
              | not mutatedBefore && safeUseStmt fvs useStmt ->
                  let
                    useStmt' = normalizeScalarExpr (substLocalVar tmp rhs useStmt)
                  in
                    Just (before <> [ useStmt' ] <> A.drop (useIdx + 1) prefix <> suffix)
            _ -> Nothing

safeUseStmt :: Array String -> PhpExpr -> Boolean
safeUseStmt fvs = case _ of
  PhpAssign _ rhs -> not (any (\fv -> varMutatedInExpr fv rhs) fvs)
  stmt -> not (any (\fv -> varMutatedInExpr fv stmt) fvs)

scanVarUsesInStmts :: String -> Array PhpExpr -> UseInfo
scanVarUsesInStmts target = foldl (scanExprUse false) { count: 0, inLoop: false, unsafe: false }
  where
  rawPat = Pattern ("$" <> safeName target)
  scanExprUse inLoop acc = case _ of
    PhpVar v | v == target ->
      acc { count = acc.count + 1, inLoop = acc.inLoop || inLoop }
    PhpAssign v rhs ->
      scanExprUse inLoop (if v == target then acc { unsafe = true } else acc) rhs
    PhpUnset v | v == target || v == safeName target -> acc { unsafe = true }
    PhpRaw s | String.contains rawPat s -> acc { unsafe = true }
    PhpAssignExpr (PhpVar v) rhs ->
      scanExprUse inLoop (if v == target then acc { unsafe = true } else acc) rhs
    PhpFunction caps _ _ _ ->
      if any (\c -> stripRef c == target) caps then acc { unsafe = true } else acc
    PhpCompactFunction caps _ _ _ ->
      if any (\c -> stripRef c == target) caps then acc { unsafe = true } else acc
    PhpWhile cond body -> foldl (scanExprUse true) (scanExprUse true acc cond) body
    other -> foldlLocalChildren (scanExprUse inLoop) acc other

varMutatedInExpr :: String -> PhpExpr -> Boolean
varMutatedInExpr target = go
  where
  rawPat = Pattern ("$" <> safeName target)
  isTargetVar = case _ of
    PhpVar v -> v == target
    _ -> false
  go = case _ of
    PhpAssign v rhs -> v == target || go rhs
    PhpUnset v -> v == target || v == safeName target
    PhpRaw s -> String.contains rawPat s
    PhpAssignExpr (PhpVar v) rhs -> v == target || go rhs
    PhpAssignExpr (PhpArrayIndex lhs _) rhs -> isTargetVar lhs || go lhs || go rhs
    PhpNamedCall fn args ->
      (not (isSafePurePhpBuiltin fn) && any isTargetVar args) || any go args
    PhpDirectCall _ args -> any isTargetVar args || any go args
    PhpCall fn args -> any isTargetVar args || go fn || any go args
    other -> anyLocalChild go other
