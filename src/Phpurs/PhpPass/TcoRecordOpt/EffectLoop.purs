-- | General flat-record state scalarization for `Effect`/`ST` `tailRecM` loops
-- | (`tco_eff_loop_*`). Replaces per-iteration `(object)[...]` state allocations
-- | with scalar local variables and simultaneous-update staging before `goto`.
module Phpurs.PhpPass.TcoRecordOpt.EffectLoop
  ( optimizeEffectLoops
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children, mapChildren)
import Phpurs.PhpPass.TcoRecordOpt.Support (hasLabel, hasTryCatch, mentionsAnyVar)

optimizeEffectLoops :: Array PhpExpr -> Array PhpExpr
optimizeEffectLoops stmts = scanAt 0 (map descendStmt stmts)

descendStmt :: PhpExpr -> PhpExpr
descendStmt = case _ of
  PhpIf c t e -> PhpIf c (optimizeEffectLoops t) (optimizeEffectLoops e)
  PhpWhile c b -> PhpWhile c (optimizeEffectLoops b)
  PhpTryCatch tb cv cb -> PhpTryCatch (optimizeEffectLoops tb) cv (optimizeEffectLoops cb)
  PhpSwitch s cs md ->
    PhpSwitch s (map (\c -> c { stmts = optimizeEffectLoops c.stmts }) cs)
      (map optimizeEffectLoops md)
  PhpAssign v rhs -> PhpAssign v (descendExpr rhs)
  PhpReturn rhs -> PhpReturn (descendExpr rhs)
  other -> descendExpr other

descendExpr :: PhpExpr -> PhpExpr
descendExpr = case _ of
  PhpFunction caps ps ret body -> PhpFunction caps ps ret (optimizeEffectLoops body)
  PhpCompactFunction caps ps ret body -> PhpCompactFunction caps ps ret (optimizeEffectLoops body)
  other -> mapChildren descendExpr other

scanAt :: Int -> Array PhpExpr -> Array PhpExpr
scanAt i stmts =
  if i + 3 >= A.length stmts then stmts
  else case tryScalarizeAt i stmts of
    Just next -> scanAt (i + 1) next
    Nothing -> scanAt (i + 1) stmts

tryScalarizeAt :: Int -> Array PhpExpr -> Maybe (Array PhpExpr)
tryScalarizeAt i stmts =
  case A.index stmts i, A.index stmts (i + 1), A.index stmts (i + 2) of
    Just (PhpAssign stateVar (PhpAssocArray initFields)),
    Just (PhpAssign resVar PhpNull),
    Just (PhpLabel loopLabel)
      | not (A.null initFields)
      , Just suffix <- String.stripPrefix (Pattern "tco_eff_loop_") loopLabel ->
          let
            doneLabel = "tco_eff_done_" <> suffix
          in
            case findLabelIndex doneLabel (i + 3) stmts of
              Nothing -> Nothing
              Just doneIdx ->
                let
                  before = A.take i stmts
                  loopBody = A.slice (i + 3) doneIdx stmts
                  afterDone = A.drop (doneIdx + 1) stmts
                  keys = map _.key initFields
                  keySet = Set.fromFoldable keys
                  scalarMap = Map.fromFoldable
                    (map (\k -> Tuple k ("__el_" <> stateVar <> "_" <> k)) keys)
                in
                  if
                    A.length (A.nub keys) /= A.length keys
                      || any (mentionsAnyVar stateVar) afterDone
                      || any hasTryCatch loopBody
                      || any (hasLabel loopLabel) loopBody
                      || not (checkBlockSafe loopLabel stateVar keys keySet loopBody) then Nothing
                  else
                    let
                      initAssigns = map
                        (\f -> PhpAssign ("__el_" <> stateVar <> "_" <> f.key) f.value)
                        initFields
                      rewrittenBody = rewriteBlock loopLabel stateVar scalarMap loopBody
                    in
                      Just
                        ( before
                            <> initAssigns
                            <> [ PhpAssign resVar PhpNull, PhpLabel loopLabel ]
                            <> rewrittenBody
                            <> [ PhpLabel doneLabel ]
                            <> afterDone
                        )
    _, _, _ -> Nothing

findLabelIndex :: String -> Int -> Array PhpExpr -> Maybe Int
findLabelIndex label idx stmts = case A.index stmts idx of
  Nothing -> Nothing
  Just (PhpLabel l) | l == label -> Just idx
  Just _ -> findLabelIndex label (idx + 1) stmts

hasExactKeys :: Array String -> Array { key :: String, value :: PhpExpr } -> Boolean
hasExactKeys keys fields =
  A.length keys == A.length fields && all (\(Tuple k f) -> k == f.key) (A.zip keys fields)

checkBlockSafe
  :: String -> String -> Array String -> Set String -> Array PhpExpr -> Boolean
checkBlockSafe label stateVar keys keySet stmts = goCheckBlock 0
  where
  goCheckBlock idx = case A.index stmts idx of
    Nothing -> true
    Just stmt -> case stmt of
      PhpAssign v (PhpAssocArray nextFields)
        | v == stateVar ->
            case A.index stmts (idx + 1) of
              Just (PhpGoto l)
                | l == label
                , hasExactKeys keys nextFields
                , all (\f -> checkExprSafe stateVar keySet f.value) nextFields ->
                    goCheckBlock (idx + 2)
              _ -> false
      PhpAssign v _ | v == stateVar -> false
      _ -> checkStmtSafe label stateVar keys keySet stmt && goCheckBlock (idx + 1)

checkStmtSafe
  :: String -> String -> Array String -> Set String -> PhpExpr -> Boolean
checkStmtSafe label stateVar keys keySet = case _ of
  PhpAssign _ rhs -> checkExprSafe stateVar keySet rhs
  PhpAssignExpr lhs rhs ->
    not (mentionsAnyVar stateVar lhs) && checkExprSafe stateVar keySet rhs
  PhpIf c t e ->
    checkExprSafe stateVar keySet c
      && checkBlockSafe label stateVar keys keySet t
      && checkBlockSafe label stateVar keys keySet e
  PhpWhile c b ->
    checkExprSafe stateVar keySet c && checkBlockSafe label stateVar keys keySet b
  PhpSwitch s cs md ->
    checkExprSafe stateVar keySet s
      && all
        ( \c -> all (checkExprSafe stateVar keySet) c.matchCases && checkBlockSafe label stateVar
            keys
            keySet
            c.stmts
        )
        cs
      && case md of
        Just d -> checkBlockSafe label stateVar keys keySet d
        Nothing -> true
  PhpReturn e -> checkExprSafe stateVar keySet e
  PhpThrow e -> checkExprSafe stateVar keySet e
  other -> checkExprSafe stateVar keySet other

checkExprSafe :: String -> Set String -> PhpExpr -> Boolean
checkExprSafe stateVar keySet = case _ of
  PhpPropertyAccess (PhpVar v) k | v == stateVar -> Set.member k keySet
  PhpRecordAccess (PhpVar v) k | v == stateVar -> Set.member k keySet
  PhpVar v -> v /= stateVar
  PhpRaw s -> not (String.contains (Pattern ("$" <> stateVar)) s)
  PhpFunction caps _ _ body ->
    not (any (\c -> c == stateVar || c == ("&" <> stateVar)) caps)
      && all (checkExprSafe stateVar keySet) body
  PhpCompactFunction caps _ _ body ->
    not (any (\c -> c == stateVar || c == ("&" <> stateVar)) caps)
      && all (checkExprSafe stateVar keySet) body
  other -> all (checkExprSafe stateVar keySet) (children other)

rewriteBlock :: String -> String -> Map String String -> Array PhpExpr -> Array PhpExpr
rewriteBlock label stateVar scalarMap stmts = goRewrite 0 []
  where
  goRewrite idx acc = case A.index stmts idx of
    Nothing -> acc
    Just stmt -> case stmt of
      PhpAssign v (PhpAssocArray nextFields)
        | v == stateVar
        , Just (PhpGoto l) <- A.index stmts (idx + 1)
        , l == label ->
            let
              jumpStmts = emitScalarJump label stateVar scalarMap nextFields
            in
              goRewrite (idx + 2) (acc <> jumpStmts)
      _ -> goRewrite (idx + 1) (A.snoc acc (rewriteStmt label stateVar scalarMap stmt))

emitScalarJump
  :: String
  -> String
  -> Map String String
  -> Array { key :: String, value :: PhpExpr }
  -> Array PhpExpr
emitScalarJump label stateVar scalarMap nextFields =
  let
    updates = A.mapMaybe
      ( \f -> case Map.lookup f.key scalarMap of
          Nothing -> Nothing
          Just sv ->
            let
              rhs' = rewriteExpr stateVar scalarMap f.value
            in
              if rhs' == PhpVar sv then Nothing else Just { sv, rhs: rhs' }
      )
      nextFields
    stages = A.mapWithIndex
      (\k u -> { tmp: "__elt_" <> stateVar <> "_" <> show k, sv: u.sv, rhs: u.rhs })
      updates
    saveStmts = map (\s -> PhpAssign s.tmp s.rhs) stages
    assignStmts = map (\s -> PhpAssign s.sv (PhpVar s.tmp)) stages
  in
    saveStmts <> assignStmts <> [ PhpGoto label ]

rewriteStmt :: String -> String -> Map String String -> PhpExpr -> PhpExpr
rewriteStmt label stateVar scalarMap = case _ of
  PhpIf c t e ->
    PhpIf (rewriteExpr stateVar scalarMap c)
      (rewriteBlock label stateVar scalarMap t)
      (rewriteBlock label stateVar scalarMap e)
  PhpWhile c b ->
    PhpWhile (rewriteExpr stateVar scalarMap c) (rewriteBlock label stateVar scalarMap b)
  PhpSwitch s cs md ->
    PhpSwitch (rewriteExpr stateVar scalarMap s)
      ( map
          ( \c ->
              { matchCases: map (rewriteExpr stateVar scalarMap) c.matchCases
              , stmts: rewriteBlock label stateVar scalarMap c.stmts
              }
          )
          cs
      )
      (map (rewriteBlock label stateVar scalarMap) md)
  PhpAssign v rhs -> PhpAssign v (rewriteExpr stateVar scalarMap rhs)
  PhpAssignExpr lhs rhs ->
    PhpAssignExpr (rewriteExpr stateVar scalarMap lhs) (rewriteExpr stateVar scalarMap rhs)
  PhpReturn e -> PhpReturn (rewriteExpr stateVar scalarMap e)
  PhpThrow e -> PhpThrow (rewriteExpr stateVar scalarMap e)
  other -> rewriteExpr stateVar scalarMap other

rewriteExpr :: String -> Map String String -> PhpExpr -> PhpExpr
rewriteExpr stateVar scalarMap expr = case expr of
  PhpPropertyAccess (PhpVar v) k | v == stateVar -> case Map.lookup k scalarMap of
    Just sv -> PhpVar sv
    Nothing -> expr
  PhpRecordAccess (PhpVar v) k | v == stateVar -> case Map.lookup k scalarMap of
    Just sv -> PhpVar sv
    Nothing -> expr
  PhpFunction caps args ret body -> PhpFunction caps args ret body
  PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret body
  other -> mapChildren (rewriteExpr stateVar scalarMap) other
