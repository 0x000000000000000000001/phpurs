-- | Loop analysis, capture-group extraction, and safety validation for
-- | `Phpurs.PhpPass.RegexCursor`.
module Phpurs.PhpPass.RegexCursor.Analyze
  ( RegexPlan
  , cuAsciiPrefixFn
  , cuDropFn
  , cuLenFn
  , findRegexPlan
  , justCls
  , nothingCls
  , regexMatchFn
  , reservedVars
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (isAssignedIn)
import Phpurs.PhpAst.Traversal (localChildren)
import Phpurs.RuntimeNames as RuntimeNames

justCls :: String
justCls = "\\Data\\Maybe\\" <> RuntimeNames.maybeJustClass

nothingCls :: String
nothingCls = "\\Data\\Maybe\\" <> RuntimeNames.maybeNothingClass

regexMatchFn :: String
regexMatchFn = "\\Data\\String\\Regex\\phpurs_regex_match"

cuDropFn :: String
cuDropFn = "\\Data\\String\\CodeUnits\\phpurs_cu_drop"

cuLenFn :: String
cuLenFn = "\\Data\\String\\CodeUnits\\phpurs_cu_length"

cuAsciiPrefixFn :: String
cuAsciiPrefixFn = "\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix"

reservedVars :: Array String
reservedVars = [ "__rc_off", "__rc_len", "__rc_pcre", "__rc_m", "__rc_ok", "__rc_d" ]

type RegexPlan =
  { reVar :: String
  , remVar :: String
  , matchVar :: String
  , groupVars :: Map String Int
  }

type MatchCall = { matchVar :: String, reVar :: String, remVar :: String }

type ValState = { valid :: Boolean, hasDrop :: Boolean }

findRegexPlan :: Array String -> Array PhpExpr -> Maybe RegexPlan
findRegexPlan paramNames tail = case collectMatchCalls tail of
  [ { matchVar, reVar, remVar } ]
    | reVar /= remVar
    , matchVar /= reVar && matchVar /= remVar
    , A.elem reVar paramNames && A.elem remVar paramNames
    , not (any (isAssignedIn reVar) tail) ->
        let
          assignCounts = buildAssignCounts tail
          groupRes = collectGroupVars matchVar tail
          gVars = groupRes.vars
          gNames = Set.fromFoldable (Map.keys gVars)
          assignedOnce v = Map.lookup v assignCounts == Just 1
        in
          if
            not (assignedOnce matchVar)
              || not groupRes.valid
              || Set.member reVar gNames
              || Set.member remVar gNames
              || Set.member matchVar gNames
              || not (all assignedOnce (A.fromFoldable gNames)) then Nothing
          else
            let
              plan = { reVar, remVar, matchVar, groupVars: gVars }
            in
              if validateLoop plan tail then Just plan else Nothing
  _ -> Nothing

buildAssignCounts :: Array PhpExpr -> Map String Int
buildAssignCounts = foldl go Map.empty
  where
  bump v = Map.alter
    ( \mb -> Just case mb of
        Just n -> n + 1
        Nothing -> 1
    )
    v
  go acc = case _ of
    PhpAssign v rhs -> go (bump v acc) rhs
    PhpAssignExpr (PhpVar v) rhs -> go (bump v acc) rhs
    PhpUnset v -> bump v acc
    other -> foldl go acc (localChildren other)

collectMatchCalls :: Array PhpExpr -> Array MatchCall
collectMatchCalls = A.concatMap go
  where
  go = case _ of
    PhpAssign m (PhpNamedCall fn [ PhpVar re, PhpVar rem ]) | fn == regexMatchFn ->
      [ { matchVar: m, reVar: re, remVar: rem } ]
    PhpIf _ t e -> collectMatchCalls t <> collectMatchCalls e
    PhpWhile _ b -> collectMatchCalls b
    PhpSwitch _ cs def ->
      A.concatMap (\c -> collectMatchCalls c.stmts) cs <> case def of
        Just d -> collectMatchCalls d
        Nothing -> []
    _ -> []

collectGroupVars :: String -> Array PhpExpr -> { valid :: Boolean, vars :: Map String Int }
collectGroupVars matchVar = foldl go { valid: true, vars: Map.empty }
  where
  go acc = case _ of
    PhpAssign g (PhpArrayIndex (PhpPropertyAccess (PhpVar m) "value0") (PhpInt k))
      | m == matchVar && k >= 0 ->
          if Map.member g acc.vars then acc { valid = false }
          else acc { vars = Map.insert g k acc.vars }
    PhpIf _ t e -> foldl go (foldl go acc t) e
    PhpWhile _ b -> foldl go acc b
    PhpSwitch _ cs def ->
      let
        acc1 = foldl (\a c -> foldl go a c.stmts) acc cs
      in
        case def of
          Just d -> foldl go acc1 d
          Nothing -> acc1
    _ -> acc

validateLoop :: RegexPlan -> Array PhpExpr -> Boolean
validateLoop plan stmts =
  let
    st = foldl (validateStmt plan) { valid: true, hasDrop: false } stmts
  in
    st.valid && st.hasDrop

validateStmt :: RegexPlan -> ValState -> PhpExpr -> ValState
validateStmt plan st stmt
  | not st.valid = st
  | otherwise = case stmt of
      PhpAssign m (PhpNamedCall fn [ PhpVar re, PhpVar rem ])
        | m == plan.matchVar && fn == regexMatchFn && re == plan.reVar && rem == plan.remVar -> st
      PhpAssign rem (PhpNamedCall fn [ PhpVar rem2, stepE ])
        | rem == plan.remVar && fn == cuDropFn && rem2 == plan.remVar ->
            st { valid = validateExpr plan stepE, hasDrop = true }
      PhpAssign g (PhpArrayIndex (PhpPropertyAccess (PhpVar m) "value0") (PhpInt k))
        | m == plan.matchVar && Map.lookup g plan.groupVars == Just k -> st
      PhpAssign lhs rhs ->
        if lhs == plan.remVar || lhs == plan.matchVar || Map.member lhs plan.groupVars then
          st { valid = false }
        else st { valid = validateExpr plan rhs }
      PhpIf c t e ->
        let
          st1 = st { valid = validateExpr plan c }
          st2 = foldl (validateStmt plan) st1 t
        in
          foldl (validateStmt plan) st2 e
      PhpWhile c b -> foldl (validateStmt plan) (st { valid = validateExpr plan c }) b
      PhpSwitch subj cs def ->
        let
          st1 = st { valid = validateExpr plan subj }
          st2 = foldl (\a c -> foldl (validateStmt plan) a c.stmts) st1 cs
        in
          case def of
            Just d -> foldl (validateStmt plan) st2 d
            Nothing -> st2
      PhpReturn e -> st { valid = validateExpr plan e }
      PhpThrow e -> st { valid = validateExpr plan e }
      PhpGoto _ -> st
      PhpLabel _ -> st
      _ -> st { valid = validateExpr plan stmt }

validateExpr :: RegexPlan -> PhpExpr -> Boolean
validateExpr plan = go
  where
  go = case _ of
    PhpVar v -> v /= plan.remVar && v /= plan.matchVar && not (Map.member v plan.groupVars)
    PhpBinOp op (PhpVar v) (PhpString "") | (op == "===" || op == "!==") && v == plan.remVar -> true
    PhpBinOp op (PhpString "") (PhpVar v) | (op == "===" || op == "!==") && v == plan.remVar -> true
    PhpNamedCall fn [ PhpVar v ] | fn == cuLenFn && v == plan.remVar -> true
    PhpInstanceOf (PhpVar m) cls | m == plan.matchVar && (cls == justCls || cls == nothingCls) ->
      true
    PhpInstanceOf (PhpVar g) cls
      | Map.member g plan.groupVars && (cls == justCls || cls == nothingCls) -> true
    PhpPropertyAccess (PhpVar g) "value0" | Map.member g plan.groupVars -> true
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> all go (localChildren other)
