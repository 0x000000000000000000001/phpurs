-- | General PHP-AST temporary-copy folding, null-coalesce simplification, and
-- | loop-invariant `STArray` reference and array-length hoisting.
module Phpurs.PhpPass.StArrayHoist
  ( foldFile
  , optimize
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis
  ( SingleEntryLoop
  , allMentionedVars
  , blockTerminates
  , collectLabels
  , isExitOnlyBlock
  , isHoistSafeLoop
  , mentionsVar
  , sliceSingleEntryTcoLoop
  )
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (mapBlocks, mapChildren, mapFunctionBodies)
import Phpurs.PhpPass.StArrayHoist.Analyze (HoistPlan, analyzeLoopArrays, matchBoxedPushRaw)
import Phpurs.PhpPass.StArrayHoist.Fold (foldStmts, isPureScalarExpr)

type RewriteMaps =
  { stRefMap :: Map String String
  , stRefSafeMap :: Map String String
  , stLenMap :: Map String String
  , plainLenMap :: Map String String
  }

buildRewriteMaps :: HoistPlan -> RewriteMaps
buildRewriteMaps plan =
  { stRefMap: Map.fromFoldable (map (\r -> Tuple r.var r.refVar) plan.stRefs)
  , stRefSafeMap: Map.fromFoldable (map (\r -> Tuple (safeName r.var) r.refVar) plan.stRefs)
  , stLenMap: Map.fromFoldable
      (A.mapMaybe (\r -> map (\lv -> Tuple r.var lv) r.lenVar) plan.stRefs)
  , plainLenMap: Map.fromFoldable (map (\p -> Tuple p.var p.lenVar) plan.plainLens)
  }

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map (transformDecl true) file.decls }

foldFile :: PhpFile -> PhpFile
foldFile file = file { decls = map (transformDecl false) file.decls }

transformDecl :: Boolean -> PhpDecl -> PhpDecl
transformDecl doHoist decl =
  decl { expression = mapFunctionBodies (processBody doHoist) decl.expression }

processBody :: Boolean -> Array PhpExpr -> Array PhpExpr
processBody doHoist stmts =
  let
    folded = foldStmts stmts
  in
    if doHoist then hoistBlock (allMentionedVars folded) folded else folded

-- | Hoist loop-invariant `STArray` references and constant array lengths out
-- | of safe TCO (`goto`) and `while` loops.
hoistBlock :: Set String -> Array PhpExpr -> Array PhpExpr
hoistBlock existing0 stmts0 = go existing0 [] 0 stmts0
  where
  go existing before i stmts
    | i >= A.length stmts = before
    | Just loop <- sliceSingleEntryTcoLoop i stmts
    , Just res <- tryHoistTcoLoop existing loop =
        go res.existing (before <> res.emitted) 0 loop.suffix
    | otherwise = case A.index stmts i of
        Just (PhpWhile cond body) ->
          let
            res = tryHoistWhile existing cond body
          in
            go res.existing (before <> res.emitted) (i + 1) stmts
        Just stmt ->
          go existing (A.snoc before (mapBlocks (hoistBlock existing) stmt)) (i + 1) stmts
        Nothing -> before

tryHoistTcoLoop
  :: Set String
  -> SingleEntryLoop
  -> Maybe { existing :: Set String, emitted :: Array PhpExpr }
tryHoistTcoLoop existing loop =
  if not (isHoistSafeLoop loop.label loop.internalLabels loop.body) then Nothing
  else
    let
      plan = analyzeLoopArrays existing loop.label loop.internalLabels loop.body
    in
      if A.null plan.stRefs && A.null plan.plainLens then Nothing
      else Just (emitHoistedTco existing plan loop)

emitHoistedTco
  :: Set String
  -> HoistPlan
  -> SingleEntryLoop
  -> { existing :: Set String, emitted :: Array PhpExpr }
emitHoistedTco existing plan loop =
  let
    { hoistStmts, unsetStmts, newVars } = buildHoistStmts plan
    maps = buildRewriteMaps plan
    peel = extractLeadingExitPeel plan loop.label loop.internalLabels loop.body
    rewrittenBody = rewriteLoopStmts maps unsetStmts loop.label loop.internalLabels loop.body
    fallthroughUnset = if blockTerminates loop.body then [] else unsetStmts
    emitted = peel <> hoistStmts <> [ PhpLabel loop.label ] <> rewrittenBody <> fallthroughUnset
  in
    { existing: Set.union existing newVars, emitted }

tryHoistWhile
  :: Set String -> PhpExpr -> Array PhpExpr -> { existing :: Set String, emitted :: Array PhpExpr }
tryHoistWhile existing cond body =
  let
    internalLabels = collectLabels body
    plan =
      if isHoistSafeLoop "" internalLabels (A.cons cond body) then
        analyzeLoopArrays existing "" internalLabels (A.cons cond body)
      else { stRefs: [], plainLens: [] }
  in
    if A.null plan.stRefs && A.null plan.plainLens then
      { existing, emitted: [ PhpWhile cond (hoistBlock existing body) ] }
    else
      let
        { hoistStmts, unsetStmts, newVars } = buildHoistStmts plan
        maps = buildRewriteMaps plan
        cond' = rewriteExpr maps cond
        body' = rewriteLoopStmts maps unsetStmts "" internalLabels body
        loopNode = PhpWhile cond' body'
        emitted =
          if cond' == cond && isPureScalarExpr cond then
            [ PhpIf cond (hoistStmts <> [ loopNode ] <> unsetStmts) [] ]
          else hoistStmts <> [ loopNode ] <> unsetStmts
      in
        { existing: Set.union existing newVars, emitted }

buildHoistStmts
  :: HoistPlan
  -> { hoistStmts :: Array PhpExpr, unsetStmts :: Array PhpExpr, newVars :: Set String }
buildHoistStmts plan =
  let
    refInits = A.concatMap
      ( \r ->
          [ PhpRaw ("$" <> r.refVar <> " = &($" <> safeName r.var <> ")->{'value'}") ]
            <> case r.lenVar of
              Just lv -> [ PhpAssign lv (PhpNamedCall "\\count" [ PhpVar r.refVar ]) ]
              Nothing -> []
      )
      plan.stRefs
    plainInits = map (\p -> PhpAssign p.lenVar (PhpNamedCall "\\count" [ PhpVar p.var ]))
      plan.plainLens
    unsetStmts = map (\r -> PhpUnset r.refVar) plan.stRefs
    newVars = Set.fromFoldable
      ( map _.refVar plan.stRefs
          <> A.mapMaybe _.lenVar plan.stRefs
          <> map _.lenVar plan.plainLens
      )
  in
    { hoistStmts: refInits <> plainInits, unsetStmts, newVars }

extractLeadingExitPeel
  :: HoistPlan -> String -> Set String -> Array PhpExpr -> Array PhpExpr
extractLeadingExitPeel plan lbl internalLabels loopBody = case A.uncons loopBody of
  Just { head: p@(PhpAssign _ PhpNull), tail } -> case A.head tail of
    Just ifStmt@(PhpIf cond t []) | peelable cond t -> [ p, ifStmt ]
    _ -> []
  Just { head: ifStmt@(PhpIf cond t []) } | peelable cond t -> [ ifStmt ]
  _ -> []
  where
  hoistedVars = map _.var plan.stRefs <> map _.var plan.plainLens
  peelable cond t =
    isExitOnlyBlock lbl internalLabels t
      && isSmallExitBlock t
      && not (any (\v -> mentionsVar v cond) hoistedVars)

isSmallExitBlock :: Array PhpExpr -> Boolean
isSmallExitBlock = case _ of
  [ PhpReturn rhs ] -> isCheapExitExpr rhs
  [ PhpAssign _ rhs, PhpGoto _ ] -> isCheapExitExpr rhs
  [ PhpGoto _ ] -> true
  _ -> false

isCheapExitExpr :: PhpExpr -> Boolean
isCheapExitExpr = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpGlobalVar _ _ -> true
  PhpGlobalSlot _ -> true
  PhpBinOp "??" (PhpGlobalSlot _) (PhpNamedCall _ []) -> true
  _ -> false

rewriteLoopStmts
  :: RewriteMaps -> Array PhpExpr -> String -> Set String -> Array PhpExpr -> Array PhpExpr
rewriteLoopStmts maps unsetStmts lbl internalLabels = A.concatMap rewriteOne
  where
  rewriteOne stmt = case stmt of
    PhpReturn _ -> unsetStmts <> [ stmt ]
    PhpThrow _ -> unsetStmts <> [ stmt ]
    PhpGoto target | target /= lbl && not (Set.member target internalLabels) ->
      unsetStmts <> [ stmt ]
    PhpIf cond t e ->
      let
        cond' = rewriteExpr maps cond
        t' =
          if isExitOnlyBlock lbl internalLabels t then unsetStmts <> t
          else rewriteLoopStmts maps unsetStmts lbl internalLabels t
        e' =
          if isExitOnlyBlock lbl internalLabels e then unsetStmts <> e
          else rewriteLoopStmts maps unsetStmts lbl internalLabels e
      in
        [ PhpIf cond' t' e' ]
    PhpWhile cond body ->
      [ PhpWhile (rewriteExpr maps cond) (rewriteLoopStmts maps unsetStmts lbl internalLabels body)
      ]
    PhpSwitch subj cases mbDef ->
      let
        rwBlock bs =
          if isExitOnlyBlock lbl internalLabels bs then unsetStmts <> bs
          else rewriteLoopStmts maps unsetStmts lbl internalLabels bs
      in
        [ PhpSwitch (rewriteExpr maps subj)
            (map (\c -> c { stmts = rwBlock c.stmts }) cases)
            (map rwBlock mbDef)
        ]
    other -> [ rewriteExpr maps other ]

rewriteExpr :: RewriteMaps -> PhpExpr -> PhpExpr
rewriteExpr maps = go
  where
  go = case _ of
    PhpNamedCall name [ PhpPropertyAccess (PhpVar v) "value" ]
      | (name == "\\count" || name == "count")
      , Just lv <- Map.lookup v maps.stLenMap -> PhpVar lv
    PhpNamedCall name [ PhpVar xs ]
      | (name == "\\count" || name == "count")
      , Just lv <- Map.lookup xs maps.plainLenMap -> PhpVar lv
    PhpAssignExpr (PhpRaw raw) rhs
      | Just sv <- matchBoxedPushRaw raw
      , Just rv <- Map.lookup sv maps.stRefSafeMap ->
          PhpAssignExpr (PhpRaw ("$" <> rv <> "[]")) (go rhs)
    PhpPropertyAccess (PhpVar v) "value"
      | Just rv <- Map.lookup v maps.stRefMap -> PhpVar rv
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren go other
