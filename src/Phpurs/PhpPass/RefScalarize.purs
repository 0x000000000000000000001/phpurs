-- | General scalar replacement for non-escaping local single-field `value`
-- | boxes (`$r = (object)["value" => $init]`), such as local `STRef`s and
-- | non-escaping `STArray` handles lowered via `EffectDirect` or `ST.Partial`.
-- |
-- | When a local variable is initialized strictly once as `(object)["value" =>
-- | init]`, dominates every reference in its function scope, is never captured
-- | by any closure, and is used solely through `->value` property accesses or
-- | the exact `($r)->{'value'}[]` push form, unboxing `$r` to a plain PHP local
-- | eliminates heap `stdClass` allocation and dynamic property-table lookups
-- | while preserving exact PHP value and copy-on-write array semantics.
module Phpurs.PhpPass.RefScalarize
  ( optimize
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, maybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (collectLabels, hasGotoTo, mentionsVar, stripRef)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (foldlLocalChildren, mapChildren)

type ScanState =
  { inits :: Map String Int
  , used :: Set String
  , bad :: Set String
  , raws :: Array String
  }

emptyScan :: Set String -> ScanState
emptyScan excluded =
  { inits: Map.empty
  , used: Set.empty
  , bad: excluded
  , raws: []
  }

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map optimizeDecl file.decls }

optimizeDecl :: PhpDecl -> PhpDecl
optimizeDecl decl = decl { expression = rewriteTopExpr decl.expression }

rewriteTopExpr :: PhpExpr -> PhpExpr
rewriteTopExpr = case _ of
  PhpNativeFunction name args ret body ->
    PhpNativeFunction name args ret (scalarizeBody (paramSet args) body)
  PhpPrivateFunction name args ret body ->
    PhpPrivateFunction name args ret (scalarizeBody (paramSet args) body)
  PhpUncurriedFunction name args ret body ->
    PhpUncurriedFunction name args ret (scalarizeBody (paramSet args) body)
  PhpCompactLoop name args ret body ->
    PhpCompactLoop name args ret (scalarizeBody (paramSet args) body)
  PhpGlobalAssign name rhs -> PhpGlobalAssign name (rewriteNested rhs)
  other -> rewriteNested other

paramSet :: Array { name :: String, type_ :: String } -> Set String
paramSet args = Set.fromFoldable (map _.name args)

closureExcluded :: Array String -> Array { name :: String, type_ :: String } -> Set String
closureExcluded caps args =
  Set.union (Set.fromFoldable (map stripRef caps)) (paramSet args)

rewriteNested :: PhpExpr -> PhpExpr
rewriteNested = case _ of
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (scalarizeBody (closureExcluded caps args) body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (scalarizeBody (closureExcluded caps args) body)
  other -> mapChildren rewriteNested other

scalarizeBody :: Set String -> Array PhpExpr -> Array PhpExpr
scalarizeBody excluded stmts0 =
  let
    nested = map rewriteNested stmts0
    st = scanBlock excluded Set.empty (emptyScan excluded) nested
    candidates = selectCandidates st
  in
    if Set.isEmpty candidates then nested
    else map (rewriteStmt candidates) nested

selectCandidates :: ScanState -> Set String
selectCandidates st = Set.fromFoldable $ A.mapMaybe keep
  (Map.toUnfoldable st.inits :: Array (Tuple String Int))
  where
  keep (Tuple v count)
    | count /= 1 = Nothing
    | Set.member v st.bad = Nothing
    | not (Set.member v st.used) = Nothing
    | hasUnsafeRaw v st.raws = Nothing
    | otherwise = Just v

pushRawFor :: String -> String
pushRawFor v = "($" <> safeName v <> ")->{'value'}[]"

hasUnsafeRaw :: String -> Array String -> Boolean
hasUnsafeRaw v = any \raw ->
  raw /= pushRawFor v && String.contains (Pattern ("$" <> safeName v)) raw

matchValueBox :: PhpExpr -> Maybe PhpExpr
matchValueBox = case _ of
  PhpAssocArray [ { key: "value", value: init } ] -> Just init
  _ -> Nothing

scanBlock :: Set String -> Set String -> ScanState -> Array PhpExpr -> ScanState
scanBlock excluded defined0 st0 stmts =
  (foldl step { defined: defined0, st: st0, idx: 0 } stmts).st
  where
  step acc stmt =
    let
      nextIdx = acc.idx + 1
    in
      case stmt of
        PhpAssign v rhs
          | Just init <- matchValueBox rhs ->
              let
                st1 = scanExpr acc.defined acc.st init
                jumpedOver = hasGotoTo (collectLabels (A.drop nextIdx stmts))
                  (A.take acc.idx stmts)
                prevCount = fromMaybe 0 (Map.lookup v st1.inits)
                bad' =
                  if
                    Set.member v excluded
                      || mentionsVar v init
                      || jumpedOver
                      || prevCount > 0 then Set.insert v st1.bad
                  else st1.bad
                inits' = Map.insert v (prevCount + 1) st1.inits
                defined' = Set.insert v acc.defined
              in
                { defined: defined'
                , st: st1 { inits = inits', bad = bad' }
                , idx: nextIdx
                }
        _ ->
          { defined: acc.defined
          , st: scanExpr acc.defined acc.st stmt
          , idx: nextIdx
          }

scanExpr :: Set String -> ScanState -> PhpExpr -> ScanState
scanExpr defined st = case _ of
  PhpAssign v rhs ->
    scanExpr defined (st { bad = Set.insert v st.bad }) rhs
  PhpUnset v ->
    st { bad = Set.insert v st.bad }
  PhpAssignExpr (PhpVar v) rhs ->
    scanExpr defined (st { bad = Set.insert v st.bad }) rhs
  PhpAssignExpr (PhpRaw raw) rhs
    | Just v <- matchPushRaw raw ->
        let
          st1 = recordValueUse defined v st
        in
          scanExpr defined st1 rhs
  PhpPropertyAccess (PhpVar v) "value" ->
    recordValueUse defined v st
  PhpVar v ->
    st { bad = Set.insert v st.bad }
  PhpRaw s ->
    st { raws = A.snoc st.raws s }
  PhpFunction caps _ _ _ ->
    st { bad = foldl (\b c -> Set.insert (stripRef c) b) st.bad caps }
  PhpCompactFunction caps _ _ _ ->
    st { bad = foldl (\b c -> Set.insert (stripRef c) b) st.bad caps }
  PhpIf cond t e ->
    let
      stC = scanExpr defined st cond
      stT = scanBlock stC.bad defined stC t
    in
      scanBlock stT.bad defined stT e
  PhpWhile cond body ->
    let
      stC = scanExpr defined st cond
    in
      scanBlock stC.bad defined stC body
  PhpTryCatch tryB errVar catchB ->
    let
      st0 = st { bad = Set.insert errVar st.bad }
      stT = scanBlock st0.bad defined st0 tryB
    in
      scanBlock stT.bad defined stT catchB
  PhpSwitch subj cases mbDef ->
    let
      stS = scanExpr defined st subj
      stC = foldl
        ( \acc c ->
            let
              accM = foldl (scanExpr defined) acc c.matchCases
            in
              scanBlock accM.bad defined accM c.stmts
        )
        stS
        cases
    in
      maybe stC (\d -> scanBlock stC.bad defined stC d) mbDef
  other ->
    foldlLocalChildren (scanExpr defined) st other

recordValueUse :: Set String -> String -> ScanState -> ScanState
recordValueUse defined v st =
  if Set.member v defined then st { used = Set.insert v st.used }
  else st { bad = Set.insert v st.bad }

-- | Match the exact push-LHS marker emitted by `STArrayOps.resolveSTArray`:
-- | `($<safeVar>)->{'value'}[]`, recovering the raw identifier when safeName is
-- | the identity (no dollar-escaped names).
matchPushRaw :: String -> Maybe String
matchPushRaw raw = do
  rest <- String.stripPrefix (Pattern "($") raw
  name <- String.stripSuffix (Pattern ")->{'value'}[]") rest
  if safeName name == name then Just name else Nothing

rewriteStmt :: Set String -> PhpExpr -> PhpExpr
rewriteStmt cands = case _ of
  PhpAssign v rhs
    | Set.member v cands
    , Just init <- matchValueBox rhs ->
        PhpAssign v (rewriteExpr cands init)
  PhpAssignExpr (PhpPropertyAccess (PhpVar v) "value") rhs
    | Set.member v cands ->
        PhpAssign v (rewriteExpr cands rhs)
  PhpIf cond t e ->
    PhpIf (rewriteExpr cands cond) (map (rewriteStmt cands) t) (map (rewriteStmt cands) e)
  PhpWhile cond body ->
    PhpWhile (rewriteExpr cands cond) (map (rewriteStmt cands) body)
  PhpTryCatch tryB errVar catchB ->
    PhpTryCatch (map (rewriteStmt cands) tryB) errVar (map (rewriteStmt cands) catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch (rewriteExpr cands subj)
      ( map
          ( \c -> c
              { matchCases = map (rewriteExpr cands) c.matchCases
              , stmts = map (rewriteStmt cands) c.stmts
              }
          )
          cases
      )
      (map (map (rewriteStmt cands)) mbDef)
  other -> rewriteExpr cands other

rewriteExpr :: Set String -> PhpExpr -> PhpExpr
rewriteExpr cands = go
  where
  go = case _ of
    PhpPropertyAccess (PhpVar v) "value"
      | Set.member v cands -> PhpVar v
    PhpRaw raw
      | Just v <- matchPushRaw raw
      , Set.member v cands -> PhpRaw ("$" <> safeName v <> "[]")
    fn@(PhpFunction _ _ _ _) -> fn
    fn@(PhpCompactFunction _ _ _ _) -> fn
    other -> mapChildren go other
