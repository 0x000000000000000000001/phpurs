-- | General ASCII + `\G`-anchored PCRE cursor optimization for TCO loops
-- | consuming a `String` parameter via `Data.String.Regex.phpurs_regex_match`
-- | and `Data.String.CodeUnits.{drop, length}` without O(N^2) suffix slicing
-- | or per-step `Maybe`/capture-array allocations.
-- |
-- | Runs AFTER `BranchClean` (unlike `StringCursor`, which runs BEFORE
-- | `BranchClean`) because it matches cleaned `phpurs_regex_match` + `drop`
-- | loop bodies once `BranchClean` has eliminated intermediate branch slots
-- | and TCO staging temporaries.
module Phpurs.PhpPass.RegexCursor
  ( optimize
  , tryRegexCursor
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (hasTryCatch, mentionsVar)
import Phpurs.PhpAst.Traversal (children, mapChildren)
import Phpurs.PhpPass.RegexCursor.Analyze
  ( RegexPlan
  , cuAsciiPrefixFn
  , cuDropFn
  , cuLenFn
  , findRegexPlan
  , justCls
  , nothingCls
  , regexMatchFn
  , reservedVars
  )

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
    | isJust (String.stripPrefix (Pattern "tco_loop_") label)
    , not (any (hasLabel label) tail)
    , not (hasTryCatch tail)
    , endsWithReturnOrThrow tail ->
        let
          paramNames = A.mapMaybe (\a -> if a.type_ == "&" then Nothing else Just a.name) args
        in
          case tryRegexCursor label paramNames body tail of
            Just rewritten -> rewritten
            Nothing -> body
  _ -> body

hasLabel :: String -> PhpExpr -> Boolean
hasLabel target = case _ of
  PhpLabel l -> l == target
  other -> any (hasLabel target) (children other)

-- | Must terminate the function (never `PhpGoto` or fallthrough) so entering
-- | the prepended ASCII fast path cannot fall through into `origBody`.
endsWithReturnOrThrow :: Array PhpExpr -> Boolean
endsWithReturnOrThrow stmts = case A.last stmts of
  Just (PhpReturn _) -> true
  Just (PhpThrow _) -> true
  _ -> false

-- | Attempt to prepend a guarded ASCII + `pcreG` cursor fast path before `origBody`.
tryRegexCursor
  :: String -> Array String -> Array PhpExpr -> Array PhpExpr -> Maybe (Array PhpExpr)
tryRegexCursor label paramNames origBody tail =
  if any (\v -> A.elem v paramNames || any (mentionsVar v) tail) reservedVars then Nothing
  else do
    plan <- findRegexPlan paramNames tail
    Just (buildRegexFastPath label plan tail <> origBody)

buildRegexFastPath :: String -> RegexPlan -> Array PhpExpr -> Array PhpExpr
buildRegexFastPath label plan tail =
  let
    needsNullFlag = any (_ > 0) (Map.values plan.groupVars)
    guardCond =
      PhpBinOp "&&"
        ( PhpBinOp "&&"
            (PhpNamedCall "\\is_string" [ PhpVar plan.remVar ])
            ( PhpNamedCall cuAsciiPrefixFn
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

suffixLabels :: String -> Array PhpExpr -> Array PhpExpr
suffixLabels suffix = map go
  where
  go = case _ of
    PhpLabel l -> PhpLabel (l <> suffix)
    PhpGoto l -> PhpGoto (l <> suffix)
    fn@(PhpFunction _ _ _ _) -> fn
    fn@(PhpCompactFunction _ _ _ _) -> fn
    other -> mapChildren go other
