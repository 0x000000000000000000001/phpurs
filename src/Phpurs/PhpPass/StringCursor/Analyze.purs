-- | Loop-shape matching, staging analysis, safety validation, and canonical
-- | `Data.String.CodeUnits` helper names for `Phpurs.PhpPass.StringCursor`.
module Phpurs.PhpPass.StringCursor.Analyze
  ( CursorAnalysis
  , UnconsLoopShape
  , allocFreshOrDefault
  , analyzeCursorBody
  , asciiCacheSlot
  , cuCharAtHelper
  , cuCountPrefixHelper
  , cuDropHelper
  , cuIsAsciiPrefixHelper
  , cuLengthHelper
  , endsWithReturn
  , hasClosureMentioning
  , hasLabel
  , matchUnconsLoop
  , mentionsVarInStmts
  , regexMatchHelper
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (freshLocalName, mentionsVar, stripRef)
import Phpurs.PhpAst.Traversal (children, localChildren)

cuDropHelper :: String
cuDropHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_drop"

cuLengthHelper :: String
cuLengthHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_length"

cuCharAtHelper :: String
cuCharAtHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_char_at"

cuCountPrefixHelper :: String
cuCountPrefixHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_count_prefix"

cuIsAsciiPrefixHelper :: String
cuIsAsciiPrefixHelper = "\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix"

asciiCacheSlot :: String
asciiCacheSlot = "__phpurs_ascii_s"

regexMatchHelper :: String
regexMatchHelper = "\\Data\\String\\Regex\\phpurs_regex_match"

allocFreshOrDefault :: Set String -> String -> String
allocFreshOrDefault used base =
  if Set.member base used then freshLocalName used (base <> "_") else base

type UnconsLoopShape =
  { sVar :: String
  , resVar :: String
  , hVar :: String
  , tVar :: String
  , nothingStmts :: Array PhpExpr
  , bodyStmts :: Array PhpExpr
  , afterIf :: Array PhpExpr
  }

type CursorAnalysis =
  { valid :: Boolean
  , hasTailJump :: Boolean
  , copyStages :: Set String
  , dropStages :: Map String PhpExpr
  }

type StageAcc =
  { copyStages :: Set String
  , dropStages :: Map String PhpExpr
  , stageNames :: Set String
  }

type ValidateCtx =
  { targetP :: String
  , targetT :: String
  , copyStages :: Set String
  , dropStages :: Map String PhpExpr
  }

type ValidateState =
  { valid :: Boolean
  , hasTailJump :: Boolean
  }

matchUnconsLoop :: String -> Array PhpExpr -> Maybe UnconsLoopShape
matchUnconsLoop param stmts = case A.uncons stmts of
  Just { head: PhpAssign sVar (PhpVar p), tail: rest1 } | p == param ->
    case A.uncons rest1 of
      Just { head: PhpAssign resVar PhpNull, tail: rest2 } ->
        case A.uncons rest2 of
          Just
            { head: PhpIf (PhpBinOp "===" (PhpVar sCond) (PhpString "")) nothingStmts justStmts
            , tail: afterIf
            } | sCond == sVar ->
            matchAsciiUncons sVar resVar nothingStmts afterIf justStmts
          _ -> Nothing
      _ -> Nothing
  _ -> Nothing

matchAsciiUncons
  :: String
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe UnconsLoopShape
matchAsciiUncons sVar resVar nothingStmts afterIf justStmts = case A.uncons justStmts of
  Just
    { head: PhpIf
        ( PhpBinOp "<"
            (PhpNamedCall "\\ord" [ PhpArrayIndex (PhpVar sOrd) (PhpInt 0) ])
            (PhpInt asciiBound)
        )
        [ PhpAssign hVar (PhpArrayIndex (PhpVar sH) (PhpInt 0))
        , PhpAssign tVar (PhpNamedCall "\\substr" [ PhpVar sT, PhpInt 1 ])
        ]
        _fallbackStmts
    , tail: bodyStmts
    }
    | asciiBound == Budget.asciiLimit && sOrd == sVar && sH == sVar && sT == sVar ->
        Just { sVar, resVar, hVar, tVar, nothingStmts, bodyStmts, afterIf }
  _ -> Nothing

analyzeCursorBody :: String -> String -> Array PhpExpr -> CursorAnalysis
analyzeCursorBody p tVar stmts =
  let
    init = collectStages p tVar stmts
      { copyStages: Set.empty, dropStages: Map.empty, stageNames: Set.empty }
    -- Every staging var must be assigned once, never read outside `$p = $stage`,
    -- and every assignment to `p` must read a known stage or `tVar` or `drop(tVar, n)`.
    stageReadsOk = all
      ( \st -> countVarAssigns st stmts == 1 && countVarReads st stmts == 1
          && allStageReadsAreAssignToP p st stmts
      )
      (A.fromFoldable init.stageNames)
    ctx = { targetP: p, targetT: tVar, copyStages: init.copyStages, dropStages: init.dropStages }
    checked = validateStmts ctx stmts { valid: stageReadsOk, hasTailJump: false }
  in
    { valid: checked.valid
    , hasTailJump: checked.hasTailJump
    , copyStages: init.copyStages
    , dropStages: init.dropStages
    }

collectStages :: String -> String -> Array PhpExpr -> StageAcc -> StageAcc
collectStages p tVar arr acc = foldl (collectStmt p tVar) acc arr

collectStmt :: String -> String -> StageAcc -> PhpExpr -> StageAcc
collectStmt p tVar acc = case _ of
  PhpAssign lhs (PhpVar rhs)
    | rhs == tVar && lhs /= p && not (Set.member lhs acc.stageNames) ->
        acc
          { copyStages = Set.insert lhs acc.copyStages
          , stageNames = Set.insert lhs acc.stageNames
          }
  PhpAssign lhs (PhpNamedCall fn [ PhpVar s, nExpr ])
    | fn == cuDropHelper && s == tVar && lhs /= p && not (Set.member lhs acc.stageNames)
    , not (mentionsVar p nExpr) && not (mentionsVar tVar nExpr) ->
        acc
          { dropStages = Map.insert lhs nExpr acc.dropStages
          , stageNames = Set.insert lhs acc.stageNames
          }
  PhpIf _ t e -> collectStages p tVar e (collectStages p tVar t acc)
  PhpWhile _ b -> collectStages p tVar b acc
  PhpSwitch _ cases def ->
    let
      acc' = foldl (\a c -> collectStages p tVar c.stmts a) acc cases
    in
      case def of
        Just d -> collectStages p tVar d acc'
        Nothing -> acc'
  _ -> acc

allStageReadsAreAssignToP :: String -> String -> Array PhpExpr -> Boolean
allStageReadsAreAssignToP targetP stage = all goStmt
  where
  goStmt = case _ of
    PhpAssign lhs (PhpVar v) | v == stage -> lhs == targetP
    PhpAssign _ rhs -> not (mentionsVar stage rhs)
    PhpIf c t e -> not (mentionsVar stage c) && all goStmt t && all goStmt e
    PhpWhile c b -> not (mentionsVar stage c) && all goStmt b
    PhpSwitch s cases def ->
      not (mentionsVar stage s)
        && all (\c -> all goStmt c.stmts) cases
        &&
          ( case def of
              Just d -> all goStmt d
              Nothing -> true
          )
    other -> not (mentionsVar stage other)

validateStmts :: ValidateCtx -> Array PhpExpr -> ValidateState -> ValidateState
validateStmts ctx arr st = foldl (validateStmt ctx) st arr

validateStmt :: ValidateCtx -> ValidateState -> PhpExpr -> ValidateState
validateStmt ctx st stmt =
  if not st.valid then st
  else case stmt of
    PhpAssign lhs rhs -> validateAssign ctx st lhs rhs
    PhpIf cond t e ->
      if not (exprOnlySafeCursorUses ctx.targetP ctx.targetT cond) then st { valid = false }
      else validateStmts ctx e (validateStmts ctx t st)
    PhpWhile cond b ->
      if not (exprOnlySafeCursorUses ctx.targetP ctx.targetT cond) then st { valid = false }
      else validateStmts ctx b st
    PhpSwitch subj cases def ->
      if not (exprOnlySafeCursorUses ctx.targetP ctx.targetT subj) then st { valid = false }
      else
        let
          st1 = foldl (\a c -> validateStmts ctx c.stmts a) st cases
        in
          case def of
            Just d -> validateStmts ctx d st1
            Nothing -> st1
    PhpReturn e ->
      if exprOnlySafeCursorUses ctx.targetP ctx.targetT e then st else st { valid = false }
    PhpGoto _ -> st
    PhpLabel _ -> st
    other ->
      if exprOnlySafeCursorUses ctx.targetP ctx.targetT other then st else st { valid = false }

validateAssign :: ValidateCtx -> ValidateState -> String -> PhpExpr -> ValidateState
validateAssign ctx st lhs rhs
  | lhs == ctx.targetP = case rhs of
      PhpVar v | v == ctx.targetT || Set.member v ctx.copyStages || Map.member v ctx.dropStages ->
        st { hasTailJump = true }
      PhpNamedCall fn [ PhpVar s, nExpr ]
        | fn == cuDropHelper && s == ctx.targetT
        , not (mentionsVar ctx.targetP nExpr)
        , not (mentionsVar ctx.targetT nExpr) ->
            st { hasTailJump = true }
      _ -> st { valid = false }
  | Set.member lhs ctx.copyStages || Map.member lhs ctx.dropStages = st
  | otherwise = case rhs of
      PhpNamedCall fn [ predE, PhpVar s ]
        | fn == cuCountPrefixHelper && s == ctx.targetT ->
            if mentionsVar ctx.targetP predE || mentionsVar ctx.targetT predE then
              st { valid = false }
            else st
      _ ->
        if exprOnlySafeCursorUses ctx.targetP ctx.targetT rhs then st else st { valid = false }

exprOnlySafeCursorUses :: String -> String -> PhpExpr -> Boolean
exprOnlySafeCursorUses targetP targetT = go
  where
  go = case _ of
    PhpVar v -> v /= targetP && v /= targetT
    PhpNamedCall fn [ PhpVar s ] | fn == cuLengthHelper && s == targetT -> true
    PhpNamedCall fn [ PhpVar s, iExpr ]
      | fn == cuCharAtHelper && s == targetT && isAtomicIdx iExpr -> go iExpr
    other -> all go (children other)

  isAtomicIdx = case _ of
    PhpInt _ -> true
    PhpVar _ -> true
    _ -> false

endsWithReturn :: Array PhpExpr -> Boolean
endsWithReturn stmts = case A.last stmts of
  Just (PhpReturn _) -> true
  _ -> false

hasLabel :: String -> PhpExpr -> Boolean
hasLabel target = case _ of
  PhpLabel l -> l == target
  other -> any (hasLabel target) (children other)

mentionsVarInStmts :: String -> Array PhpExpr -> Boolean
mentionsVarInStmts target = any (mentionsVar target)

countVarAssigns :: String -> Array PhpExpr -> Int
countVarAssigns target = foldl (\acc e -> acc + go e) 0
  where
  go = case _ of
    PhpAssign lhs rhs -> (if lhs == target then 1 else 0) + go rhs
    other -> foldl (\a e -> a + go e) 0 (localChildren other)

countVarReads :: String -> Array PhpExpr -> Int
countVarReads target = foldl (\acc e -> acc + go e) 0
  where
  go = case _ of
    PhpVar v -> if v == target then 1 else 0
    PhpAssign _ rhs -> go rhs
    PhpFunction caps _ _ _ -> if any (\c -> stripRef c == target) caps then 1 else 0
    PhpCompactFunction caps _ _ _ -> if any (\c -> stripRef c == target) caps then 1 else 0
    other -> foldl (\a e -> a + go e) 0 (localChildren other)

hasClosureMentioning :: Set String -> Array PhpExpr -> Boolean
hasClosureMentioning vars = any go
  where
  go = case _ of
    PhpFunction caps _ _ body ->
      any (\c -> Set.member (stripRef c) vars) caps
        || any (\v -> mentionsVarInStmts v body) (A.fromFoldable vars)
    PhpCompactFunction caps _ _ body ->
      any (\c -> Set.member (stripRef c) vars) caps
        || any (\v -> mentionsVarInStmts v body) (A.fromFoldable vars)
    other -> any go (children other)
