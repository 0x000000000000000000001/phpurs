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
import Data.Maybe (Maybe(..), isJust)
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

-- | Simplify null-coalescing ternaries and forward single-use or alias temps.
foldStmts :: Array PhpExpr -> Array PhpExpr
foldStmts stmts = forwardTemps (map normalizeExpr stmts)

normalizeExpr :: PhpExpr -> PhpExpr
normalizeExpr expr = case mapChildren normalizeExpr expr of
  PhpFunction caps args ret body -> PhpFunction caps args ret (forwardTemps body)
  PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret (forwardTemps body)
  PhpIf cond t e -> PhpIf cond (forwardTemps t) (forwardTemps e)
  PhpWhile cond body -> PhpWhile cond (forwardTemps body)
  PhpTryCatch tryB errVar catchB -> PhpTryCatch (forwardTemps tryB) errVar (forwardTemps catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = forwardTemps c.stmts }) cases) (map forwardTemps mbDef)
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

forwardTemps :: Array PhpExpr -> Array PhpExpr
forwardTemps stmts
  | not (hasTempCopyAssign stmts) = stmts
  | otherwise = A.fromFoldable (List.reverse (go Nil 0 stmts))
      where
      go acc i cur = case A.index cur i of
        Nothing -> acc
        Just head -> case head of
          PhpAssign tmp _ | isTempCopyVar tmp ->
            let
              tail = A.drop (i + 1) cur
            in
              case tryFoldHead head tail of
                Just tail' -> go acc 0 tail'
                Nothing -> go (Cons head acc) (i + 1) cur
          _ -> go (Cons head acc) (i + 1) cur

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
              span' = map (normalizeExpr <<< substLocalVar tmp (PhpVar src)) span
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
                    useStmt' = normalizeExpr (substLocalVar tmp rhs useStmt)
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
