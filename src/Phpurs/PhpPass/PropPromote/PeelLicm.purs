-- | Peel one-time `HoistCafs` LICM guards (`if (!$__phpurs_licm_k_init)` /
-- | `if ($__phpurs_licm_k === null)`) out of TCO and `while` loops after
-- | peeling the leading 0-trip exit check, preserving exact 0-trip laziness
-- | and unlocking `ScalarInduction` on loops with hoisted calls.
module Phpurs.PhpPass.PropPromote.PeelLicm
  ( peelLicmInits
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis
  ( SingleEntryLoop
  , collectAssigned
  , collectLabels
  , hasGotoTo
  , isExitOnlyBlock
  , mentionsVar
  , sliceSingleEntryTcoLoop
  , stripRef
  )
import Phpurs.PhpAst.Traversal (localChildren, mapBlocks)
import Phpurs.PhpPass.BranchClean.TcoTemps (elimTcoTemps)

peelLicmInits :: Array PhpExpr -> Array PhpExpr
peelLicmInits stmts0 = go [] 0 stmts0
  where
  go before i stmts
    | i >= A.length stmts = before
    | Just loop <- sliceSingleEntryTcoLoop i stmts
    , Just res <- tryPeelLicm before loop =
        go (res.before' <> res.emitted) 0 loop.suffix
    | otherwise = case A.index stmts i of
        Just (PhpWhile cond body) ->
          let
            after = A.drop (i + 1) stmts
          in
            case tryPeelWhileLicm before cond body after of
              Just emitted -> go (before <> emitted) (i + 1) stmts
              Nothing -> go (A.snoc before (PhpWhile cond (peelLicmInits body))) (i + 1) stmts
        Just stmt -> go (A.snoc before (mapBlocks peelLicmInits stmt)) (i + 1) stmts
        Nothing -> before

type LicmPeelRes =
  { before' :: Array PhpExpr
  , emitted :: Array PhpExpr
  }

tryPeelLicm :: Array PhpExpr -> SingleEntryLoop -> Maybe LicmPeelRes
tryPeelLicm before loop = case A.unsnoc before of
  Just { init: init1, last: PhpAssign flagVar (PhpBoolean false) }
    | Just valVar <- String.stripSuffix (Pattern "_init") flagVar
    , isJust (String.stripPrefix (Pattern "__phpurs_licm_") valVar) ->
        case A.unsnoc init1 of
          Just { init: beforeInit, last: PhpAssign valVar2 PhpNull } | valVar2 == valVar ->
            if
              any (mentionsVar flagVar) beforeInit
                || any (mentionsVar flagVar) loop.suffix
                || any (mentionsVar valVar) beforeInit
                || any (mentionsVar valVar) loop.suffix then Nothing
            else peelOneLicm beforeInit valVar flagVar loop
          _ -> Nothing
  _ -> Nothing

peelOneLicm :: Array PhpExpr -> String -> String -> SingleEntryLoop -> Maybe LicmPeelRes
peelOneLicm beforeInit valVar flagVar loop = do
  { head: exitIf, tail: restBody } <- A.uncons loop.body
  case exitIf of
    PhpIf _ exitBody [] | isExitOnlyBlock loop.label loop.internalLabels exitBody -> do
      guardIdx <- A.findIndex (isLicmGuard valVar flagVar) restBody
      let
        preGuard = A.take guardIdx restBody
        postGuard = A.drop (guardIdx + 1) restBody
      guardStmt <- A.index restBody guardIdx
      initExpr <- extractLicmExpr valVar flagVar guardStmt
      let
        modifiedBefore = Set.union (collectAssigned preGuard) (collectAssigned postGuard)
        exprVars = collectReadVars initExpr
      if
        mentionsVar valVar exitIf || mentionsVar flagVar exitIf
          || any (mentionsVar flagVar) preGuard
          || any (mentionsVar flagVar) postGuard
          || any (mentionsVar valVar) preGuard
          || any isBranchOrExit preGuard
          || hasRawDollar initExpr
          || not (Set.isEmpty (Set.intersection modifiedBefore exprVars)) then Nothing
      else
        let
          cleanLoop = elimTcoTemps ([ PhpLabel loop.label, exitIf ] <> preGuard <> postGuard)
          emitted = [ exitIf, PhpAssign valVar initExpr ] <> cleanLoop
        in
          Just { before': beforeInit, emitted }
    _ -> Nothing

isLicmGuard :: String -> String -> PhpExpr -> Boolean
isLicmGuard valVar flagVar stmt = isJust (extractLicmExpr valVar flagVar stmt)

extractLicmExpr :: String -> String -> PhpExpr -> Maybe PhpExpr
extractLicmExpr valVar flagVar = case _ of
  PhpIf (PhpUnaryOp "!" (PhpVar fv1))
    [ PhpAssign vv initExpr, PhpAssign fv2 (PhpBoolean true) ]
    [] | fv1 == flagVar && fv2 == flagVar && vv == valVar -> Just initExpr
  _ -> Nothing

tryPeelWhileLicm
  :: Array PhpExpr -> PhpExpr -> Array PhpExpr -> Array PhpExpr -> Maybe (Array PhpExpr)
tryPeelWhileLicm before cond body after
  | not (isPureWhileCond cond) = Nothing
  | otherwise =
      let
        lbls = collectLabels body
      in
        if not (Set.isEmpty lbls) && (hasGotoTo lbls before || hasGotoTo lbls after) then Nothing
        else do
          guardIdx <- A.findIndex (isJust <<< extractNullLicmVar) body
          guardStmt <- A.index body guardIdx
          valVar <- extractNullLicmVar guardStmt
          let
            pre = A.take guardIdx body
            post = A.drop (guardIdx + 1) body
            restMod = Set.union (collectAssigned pre) (collectAssigned post)
            reads = Set.delete valVar (collectReadVars guardStmt)
          if
            any isBranchOrExit pre || any (mentionsVar valVar) pre
              || Set.member valVar restMod
              || hasRawDollar guardStmt
              || not (Set.isEmpty (Set.intersection restMod reads)) then Nothing
          else Just [ PhpIf cond [ guardStmt, PhpWhile cond (peelLicmInits (pre <> post)) ] [] ]

isPureWhileCond :: PhpExpr -> Boolean
isPureWhileCond = go
  where
  go = case _ of
    PhpVar _ -> true
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    PhpNull -> true
    PhpBinOp _ l r -> go l && go r
    PhpUnaryOp _ e -> go e
    PhpPropertyAccess e _ -> go e
    PhpRecordAccess e _ -> go e
    PhpArrayIndex a i -> go a && go i
    PhpNamedCall "\\count" [ e ] -> go e
    PhpInstanceOf e _ -> go e
    _ -> false

extractNullLicmVar :: PhpExpr -> Maybe String
extractNullLicmVar = case _ of
  PhpIf (PhpBinOp "===" (PhpVar v) PhpNull) t []
    | isJust (String.stripPrefix (Pattern "__phpurs_licm_") v) && not (A.null t) -> Just v
  _ -> Nothing

isBranchOrExit :: PhpExpr -> Boolean
isBranchOrExit = case _ of
  PhpIf _ _ _ -> true
  PhpWhile _ _ -> true
  PhpSwitch _ _ _ -> true
  PhpTryCatch _ _ _ -> true
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpGoto _ -> true
  PhpLabel _ -> true
  _ -> false

collectReadVars :: PhpExpr -> Set String
collectReadVars = go Set.empty
  where
  go acc = case _ of
    PhpVar v -> Set.insert v acc
    PhpFunction caps _ _ _ -> Set.union acc (Set.fromFoldable (map stripRef caps))
    PhpCompactFunction caps _ _ _ -> Set.union acc (Set.fromFoldable (map stripRef caps))
    other -> foldl go acc (localChildren other)

hasRawDollar :: PhpExpr -> Boolean
hasRawDollar = case _ of
  PhpRaw s -> String.contains (Pattern "$") s
  other -> any hasRawDollar (localChildren other)
