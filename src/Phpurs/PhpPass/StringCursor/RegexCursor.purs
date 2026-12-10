-- | General ASCII + `\G`-anchored PCRE cursor optimization for TCO loops
-- | consuming a `String` parameter via `Data.String.Regex.phpurs_regex_match`
-- | and `Data.String.CodeUnits.{drop, length}` without O(N^2) suffix slicing
-- | or per-step `Maybe`/capture-array allocations.
module Phpurs.PhpPass.StringCursor.RegexCursor
  ( optimize
  , tryRegexCursor
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.String as String
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children, localChildren, mapChildren)
import Phpurs.PhpPass.StringCursor.Analyze (hasLabel, hasTryCatch, mentionsVar)
import Phpurs.PhpPass.StringCursor.Rewrite (suffixLabels)

justCls :: String
justCls = "\\Data\\Maybe\\Data_Maybe_Just"

nothingCls :: String
nothingCls = "\\Data\\Maybe\\Data_Maybe_Nothing"

regexMatchFn :: String
regexMatchFn = "\\Data\\String\\Regex\\phpurs_regex_match"

cuDropFn :: String
cuDropFn = "\\Data\\String\\CodeUnits\\phpurs_cu_drop"

cuLenFn :: String
cuLenFn = "\\Data\\String\\CodeUnits\\phpurs_cu_length"

type RegexPlan =
  { reVar :: String
  , remVar :: String
  , matchVar :: String
  , groupVars :: Map String Int
  }

reservedVars :: Array String
reservedVars = [ "__rc_off", "__rc_len", "__rc_pcre", "__rc_m", "__rc_ok", "__rc_d" ]

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map optimizeDecl file.decls }

optimizeDecl :: PhpDecl -> PhpDecl
optimizeDecl decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl { expression = PhpNativeFunction name args ret (optimizeBody args body) }
  PhpPrivateFunction name args ret body ->
    decl { expression = PhpPrivateFunction name args ret (optimizeBody args body) }
  PhpUncurriedFunction name args ret body ->
    decl { expression = PhpUncurriedFunction name args ret (optimizeBody args body) }
  _ -> decl

optimizeBody :: Array { name :: String, type_ :: String } -> Array PhpExpr -> Array PhpExpr
optimizeBody args body = case A.uncons body of
  Just { head: PhpLabel label, tail }
    | String.take 9 label == "tco_loop_"
    , not (any (hasLabel label) tail)
    , not (any hasTryCatch tail)
    , endsWithTerminator tail ->
        let
          paramNames = A.mapMaybe (\a -> if a.type_ == "&" then Nothing else Just a.name) args
        in
          case tryRegexCursor label paramNames body tail of
            Just rewritten -> rewritten
            Nothing -> body
  _ -> body

endsWithTerminator :: Array PhpExpr -> Boolean
endsWithTerminator stmts = case A.last stmts of
  Just (PhpReturn _) -> true
  Just (PhpThrow _) -> true
  _ -> false

-- | Attempt to prepend a guarded ASCII + `pcreG` cursor fast path before `origBody`.
tryRegexCursor
  :: String -> Array String -> Array PhpExpr -> Array PhpExpr -> Maybe (Array PhpExpr)
tryRegexCursor label paramNames origBody tail =
  if any (\v -> A.elem v paramNames || mentionsVar v tail) reservedVars then Nothing
  else do
    plan <- findRegexPlan paramNames tail
    Just (buildRegexFastPath label plan tail <> origBody)

findRegexPlan :: Array String -> Array PhpExpr -> Maybe RegexPlan
findRegexPlan paramNames tail = case collectMatchCalls tail of
  [ { matchVar, reVar, remVar } ]
    | reVar /= remVar
    , matchVar /= reVar && matchVar /= remVar
    , A.elem reVar paramNames && A.elem remVar paramNames
    , not (isAssignedIn reVar tail)
    , countAssigns matchVar tail == 1 ->
        let
          groupRes = collectGroupVars matchVar tail
          gVars = groupRes.vars
          gNames = Set.fromFoldable (Map.keys gVars)
        in
          if
            not groupRes.valid
              || Set.member reVar gNames
              || Set.member remVar gNames
              || Set.member matchVar gNames
              || not (all (\gv -> countAssigns gv tail == 1) (A.fromFoldable gNames)) then Nothing
          else
            let
              plan = { reVar, remVar, matchVar, groupVars: gVars }
            in
              if validateLoop plan tail then Just plan else Nothing
  _ -> Nothing

type MatchCall = { matchVar :: String, reVar :: String, remVar :: String }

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

isAssignedIn :: String -> Array PhpExpr -> Boolean
isAssignedIn target = any go
  where
  go = case _ of
    PhpAssign v rhs -> v == target || go rhs
    PhpAssignExpr (PhpVar v) rhs -> v == target || go rhs
    PhpUnset v -> v == target
    other -> any go (localChildren other)

countAssigns :: String -> Array PhpExpr -> Int
countAssigns target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpAssign v rhs -> (if v == target then 1 else 0) + go rhs
    PhpAssignExpr (PhpVar v) rhs -> (if v == target then 1 else 0) + go rhs
    PhpUnset v -> if v == target then 1 else 0
    other -> foldl (\acc c -> acc + go c) 0 (localChildren other)

validateLoop :: RegexPlan -> Array PhpExpr -> Boolean
validateLoop plan stmts =
  let
    st = foldl (validateStmt plan) { valid: true, hasDrop: false } stmts
  in
    st.valid && st.hasDrop

type ValState = { valid :: Boolean, hasDrop :: Boolean }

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
    other -> all go (children other)

buildRegexFastPath :: String -> RegexPlan -> Array PhpExpr -> Array PhpExpr
buildRegexFastPath label plan tail =
  let
    needsNullFlag = any (_ > 0) (Map.values plan.groupVars)
    guardCond =
      PhpBinOp "&&"
        ( PhpBinOp "&&"
            (PhpNamedCall "\\is_string" [ PhpVar plan.remVar ])
            ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix"
                [ PhpVar plan.remVar, PhpNamedCall "\\strlen" [ PhpVar plan.remVar ] ]
            )
        )
        ( PhpBinOp "&&"
            (PhpNamedCall "\\is_object" [ PhpVar plan.reVar ])
            (PhpNamedCall "isset" [ PhpPropertyAccess (PhpVar plan.reVar) "pcreG" ])
        )
    initStmts =
      [ PhpAssign "__rc_off" (PhpInt 0)
      , PhpAssign "__rc_len" (PhpNamedCall "\\strlen" [ PhpVar plan.remVar ])
      , PhpAssign "__rc_pcre" (PhpPropertyAccess (PhpVar plan.reVar) "pcreG")
      , PhpAssign "__rc_m" (PhpArray [])
      , PhpLabel (label <> "__rc")
      ]
    rewritten = rewriteStmts plan needsNullFlag (suffixLabels "__rc" tail)
  in
    [ PhpIf guardCond (initStmts <> rewritten) [] ]

rewriteStmts :: RegexPlan -> Boolean -> Array PhpExpr -> Array PhpExpr
rewriteStmts plan needsNull = A.concatMap goStmt
  where
  goStmt = case _ of
    PhpAssign m (PhpNamedCall fn [ PhpVar _, PhpVar _ ])
      | m == plan.matchVar && fn == regexMatchFn ->
          let
            flagArg = if needsNull then PhpRaw "\\PREG_UNMATCHED_AS_NULL" else PhpInt 0
            call = PhpNamedCall "\\preg_match"
              [ PhpVar "__rc_pcre"
              , PhpVar plan.remVar
              , PhpVar "__rc_m"
              , flagArg
              , PhpVar "__rc_off"
              ]
          in
            [ PhpAssign "__rc_ok" (PhpBinOp "===" call (PhpInt 1)) ]
    PhpAssign g (PhpArrayIndex (PhpPropertyAccess (PhpVar m) "value0") (PhpInt k))
      | m == plan.matchVar && Map.lookup g plan.groupVars == Just k ->
          if k == 0 then []
          else [ PhpAssign g (PhpBinOp "??" (PhpArrayIndex (PhpVar "__rc_m") (PhpInt k)) PhpNull) ]
    PhpAssign rem (PhpNamedCall fn [ PhpVar _, stepE ])
      | rem == plan.remVar && fn == cuDropFn ->
          [ PhpAssign "__rc_d" (rewriteExpr plan stepE)
          , PhpIf (PhpBinOp ">" (PhpVar "__rc_d") (PhpInt 0))
              [ PhpAssign "__rc_off" (PhpBinOp "+" (PhpVar "__rc_off") (PhpVar "__rc_d"))
              , PhpIf (PhpBinOp ">" (PhpVar "__rc_off") (PhpVar "__rc_len"))
                  [ PhpAssign "__rc_off" (PhpVar "__rc_len") ]
                  []
              ]
              []
          ]
    PhpIf cond t e -> case rewriteExpr plan cond of
      PhpBoolean true -> rewriteStmts plan needsNull t
      PhpBoolean false -> rewriteStmts plan needsNull e
      cond' -> [ PhpIf cond' (rewriteStmts plan needsNull t) (rewriteStmts plan needsNull e) ]
    PhpWhile cond b ->
      [ PhpWhile (rewriteExpr plan cond) (rewriteStmts plan needsNull b) ]
    PhpSwitch subj cs def ->
      [ PhpSwitch (rewriteExpr plan subj)
          (map (\c -> c { stmts = rewriteStmts plan needsNull c.stmts }) cs)
          (map (rewriteStmts plan needsNull) def)
      ]
    other -> [ rewriteExpr plan other ]

rewriteExpr :: RegexPlan -> PhpExpr -> PhpExpr
rewriteExpr plan = go
  where
  go = case _ of
    PhpBinOp "===" (PhpVar v) (PhpString "") | v == plan.remVar ->
      PhpBinOp ">=" (PhpVar "__rc_off") (PhpVar "__rc_len")
    PhpBinOp "===" (PhpString "") (PhpVar v) | v == plan.remVar ->
      PhpBinOp ">=" (PhpVar "__rc_off") (PhpVar "__rc_len")
    PhpBinOp "!==" (PhpVar v) (PhpString "") | v == plan.remVar ->
      PhpBinOp "<" (PhpVar "__rc_off") (PhpVar "__rc_len")
    PhpBinOp "!==" (PhpString "") (PhpVar v) | v == plan.remVar ->
      PhpBinOp "<" (PhpVar "__rc_off") (PhpVar "__rc_len")
    PhpNamedCall fn [ PhpVar v ] | fn == cuLenFn && v == plan.remVar ->
      PhpBinOp "-" (PhpVar "__rc_len") (PhpVar "__rc_off")
    PhpNamedCall fn [ PhpPropertyAccess (PhpVar g) "value0" ]
      | fn == cuLenFn, Just k <- Map.lookup g plan.groupVars ->
          PhpNamedCall "\\strlen" [ groupValExpr g k ]
    PhpInstanceOf (PhpVar m) cls | m == plan.matchVar && cls == justCls ->
      PhpVar "__rc_ok"
    PhpInstanceOf (PhpVar m) cls | m == plan.matchVar && cls == nothingCls ->
      PhpUnaryOp "!" (PhpVar "__rc_ok")
    PhpInstanceOf (PhpVar g) cls
      | Just k <- Map.lookup g plan.groupVars ->
          if cls == justCls then
            if k == 0 then PhpBoolean true else PhpBinOp "!==" (PhpVar g) PhpNull
          else if k == 0 then PhpBoolean false
          else PhpBinOp "===" (PhpVar g) PhpNull
    PhpPropertyAccess (PhpVar g) "value0"
      | Just k <- Map.lookup g plan.groupVars -> groupValExpr g k
    other -> mapChildren go other
  groupValExpr g k =
    if k == 0 then PhpArrayIndex (PhpVar "__rc_m") (PhpInt 0) else PhpVar g
