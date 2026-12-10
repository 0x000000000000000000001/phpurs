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
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.StArrayHoist.Analyze
  ( HoistPlan
  , allMentionedVars
  , analyzeLoopArrays
  , collectLabels
  , containsGoto
  , hasGotoTo
  , isExitOnlyBlock
  , isHoistSafeLoop
  , isTcoLoopLabel
  )
import Phpurs.PhpPass.StArrayHoist.Fold (foldStmts, isPureScalarExpr, stmtMentionsVar)

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map (transformDecl true) file.decls }

foldFile :: PhpFile -> PhpFile
foldFile file = file { decls = map (transformDecl false) file.decls }

transformDecl :: Boolean -> PhpDecl -> PhpDecl
transformDecl doHoist decl = decl { expression = transformTopExpr doHoist decl.expression }

transformTopExpr :: Boolean -> PhpExpr -> PhpExpr
transformTopExpr doHoist = case _ of
  PhpNativeFunction name args ret body -> PhpNativeFunction name args ret (processBody doHoist body)
  PhpPrivateFunction name args ret body -> PhpPrivateFunction name args ret
    (processBody doHoist body)
  PhpUncurriedFunction name args ret body ->
    PhpUncurriedFunction name args ret (processBody doHoist body)
  PhpCompactLoop name args ret body -> PhpCompactLoop name args ret (processBody doHoist body)
  PhpGlobalAssign name rhs -> PhpGlobalAssign name (transformNested doHoist rhs)
  other -> transformNested doHoist other

transformNested :: Boolean -> PhpExpr -> PhpExpr
transformNested doHoist = case _ of
  PhpFunction caps args ret body -> PhpFunction caps args ret (processBody doHoist body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (processBody doHoist body)
  other -> mapChildren (transformNested doHoist) other

processBody :: Boolean -> Array PhpExpr -> Array PhpExpr
processBody doHoist stmts =
  let
    folded = foldStmts stmts
  in
    if doHoist then hoistBlock (allMentionedVars folded) folded else folded

-- | Hoist loop-invariant `STArray` references and constant array lengths out
-- | of safe TCO (`goto`) and `while` loops.
hoistBlock :: Set String -> Array PhpExpr -> Array PhpExpr
hoistBlock existing0 = go existing0 []
  where
  go existing before remaining = case A.uncons remaining of
    Nothing -> before
    Just { head, tail } -> case head of
      PhpLabel lbl | isTcoLoopLabel lbl ->
        case tryHoistTcoLoop existing before lbl tail of
          Just res -> go res.existing (before <> res.emitted) res.afterLoop
          Nothing -> go existing (A.snoc before head) tail
      PhpWhile cond body ->
        let
          res = tryHoistWhile existing cond body
        in
          go res.existing (before <> res.emitted) tail
      other ->
        go existing (A.snoc before (hoistSubBlocks existing other)) tail

hoistSubBlocks :: Set String -> PhpExpr -> PhpExpr
hoistSubBlocks existing = case _ of
  PhpIf cond t e -> PhpIf cond (hoistBlock existing t) (hoistBlock existing e)
  PhpTryCatch tryB errVar catchB ->
    PhpTryCatch (hoistBlock existing tryB) errVar (hoistBlock existing catchB)
  PhpSwitch subj cases mbDef ->
    PhpSwitch subj (map (\c -> c { stmts = hoistBlock existing c.stmts }) cases)
      (map (hoistBlock existing) mbDef)
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (hoistBlock (allMentionedVars body) body)
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (hoistBlock (allMentionedVars body) body)
  other -> mapChildren (hoistSubBlocks existing) other

tryHoistTcoLoop
  :: Set String
  -> Array PhpExpr
  -> String
  -> Array PhpExpr
  -> Maybe { existing :: Set String, emitted :: Array PhpExpr, afterLoop :: Array PhpExpr }
tryHoistTcoLoop existing before lbl tail = do
  lastBackIdx <- A.findLastIndex (containsGoto lbl) tail
  let
    loopBody = A.take (lastBackIdx + 1) tail
    afterLoop = A.drop (lastBackIdx + 1) tail
    internalLabels = collectLabels loopBody
    protected = Set.insert lbl internalLabels
  if
    hasGotoTo protected before || hasGotoTo protected afterLoop
      || not (isHoistSafeLoop lbl internalLabels loopBody) then Nothing
  else
    let
      plan = analyzeLoopArrays existing lbl internalLabels loopBody
    in
      if A.null plan.stRefs && A.null plan.plainLens then Nothing
      else Just (emitHoistedTco existing plan lbl internalLabels loopBody afterLoop)

emitHoistedTco
  :: Set String
  -> HoistPlan
  -> String
  -> Set String
  -> Array PhpExpr
  -> Array PhpExpr
  -> { existing :: Set String, emitted :: Array PhpExpr, afterLoop :: Array PhpExpr }
emitHoistedTco existing plan lbl internalLabels loopBody afterLoop =
  let
    { hoistStmts, unsetStmts, newVars } = buildHoistStmts plan
    peel = extractLeadingExitPeel plan lbl internalLabels loopBody
    rewrittenBody = rewriteLoopStmts plan unsetStmts lbl internalLabels loopBody
    fallthroughUnset = if endsUnconditionally loopBody then [] else unsetStmts
    emitted = peel <> hoistStmts <> [ PhpLabel lbl ] <> rewrittenBody <> fallthroughUnset
  in
    { existing: Set.union existing newVars, emitted, afterLoop }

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
        cond' = rewriteExpr plan cond
        body' = rewriteLoopStmts plan unsetStmts "" internalLabels body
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
      && not (any (\v -> stmtMentionsVar v cond) hoistedVars)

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

endsUnconditionally :: Array PhpExpr -> Boolean
endsUnconditionally stmts = case A.last stmts of
  Just (PhpGoto _) -> true
  Just (PhpReturn _) -> true
  Just (PhpThrow _) -> true
  Just (PhpIf _ t e) -> endsUnconditionally t && endsUnconditionally e
  _ -> false

rewriteLoopStmts
  :: HoistPlan -> Array PhpExpr -> String -> Set String -> Array PhpExpr -> Array PhpExpr
rewriteLoopStmts plan unsetStmts lbl internalLabels = A.concatMap rewriteOne
  where
  rewriteOne stmt = case stmt of
    PhpReturn _ -> unsetStmts <> [ stmt ]
    PhpThrow _ -> unsetStmts <> [ stmt ]
    PhpGoto target | target /= lbl && not (Set.member target internalLabels) ->
      unsetStmts <> [ stmt ]
    PhpIf cond t e ->
      let
        cond' = rewriteExpr plan cond
        t' =
          if isExitOnlyBlock lbl internalLabels t then unsetStmts <> t
          else rewriteLoopStmts plan unsetStmts lbl internalLabels t
        e' =
          if isExitOnlyBlock lbl internalLabels e then unsetStmts <> e
          else rewriteLoopStmts plan unsetStmts lbl internalLabels e
      in
        [ PhpIf cond' t' e' ]
    PhpWhile cond body ->
      [ PhpWhile (rewriteExpr plan cond) (rewriteLoopStmts plan unsetStmts lbl internalLabels body)
      ]
    PhpSwitch subj cases mbDef ->
      let
        rwBlock bs =
          if isExitOnlyBlock lbl internalLabels bs then unsetStmts <> bs
          else rewriteLoopStmts plan unsetStmts lbl internalLabels bs
      in
        [ PhpSwitch (rewriteExpr plan subj)
            (map (\c -> c { stmts = rwBlock c.stmts }) cases)
            (map rwBlock mbDef)
        ]
    other -> [ rewriteExpr plan other ]

rewriteExpr :: HoistPlan -> PhpExpr -> PhpExpr
rewriteExpr plan = go
  where
  stRefMap :: Map String String
  stRefMap = Map.fromFoldable (map (\r -> Tuple r.var r.refVar) plan.stRefs)

  stLenMap :: Map String String
  stLenMap = Map.fromFoldable
    (A.mapMaybe (\r -> map (\lv -> Tuple r.var lv) r.lenVar) plan.stRefs)

  plainLenMap :: Map String String
  plainLenMap = Map.fromFoldable (map (\p -> Tuple p.var p.lenVar) plan.plainLens)
  go = case _ of
    PhpNamedCall name [ PhpPropertyAccess (PhpVar v) "value" ]
      | (name == "\\count" || name == "count")
      , Just lv <- Map.lookup v stLenMap -> PhpVar lv
    PhpNamedCall name [ PhpVar xs ]
      | (name == "\\count" || name == "count")
      , Just lv <- Map.lookup xs plainLenMap -> PhpVar lv
    PhpPropertyAccess (PhpVar v) "value"
      | Just rv <- Map.lookup v stRefMap -> PhpVar rv
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren go other
