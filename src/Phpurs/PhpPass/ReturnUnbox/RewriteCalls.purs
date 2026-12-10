-- | Non-escaping call-site rewriting (statement patterns and expression
-- | recursion) for `Phpurs.PhpPass.ReturnUnbox`.
module Phpurs.PhpPass.ReturnUnbox.RewriteCalls
  ( rewriteCallStmts
  , rewriteInExpr
  ) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Foldable (foldl, foldr)
import Data.Map (Map)
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (allMentionedVars, stripRef)
import Phpurs.PhpPass.ReturnUnbox.Project
  ( RewrittenArgs
  , StepOut
  , emitPatternA
  , emitPatternB1
  , emitPatternB2
  , emitReturnProj
  , hasProjectedRead
  , isOnlyProjectedIn
  )
import Phpurs.PhpPass.ReturnUnbox.Support
  ( RewriteResult
  , UnboxTarget
  , isOutParamName
  , isPureCalleeExpr
  , matchTargetCall
  , parseValueFieldIndex
  )

type CallCtx =
  { ns :: Array String
  , localToId :: Map String String
  , targets :: Map String UnboxTarget
  }

type ExprResult =
  { expr :: PhpExpr
  , nextId :: Int
  , used :: Set String
  }

type ExprState = { nextId :: Int, used :: Set String }

rewriteCallStmts
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> Set String
  -> Int
  -> Array PhpExpr
  -> RewriteResult
rewriteCallStmts ns localToId targets = goBlock { ns, localToId, targets }

-- | Precompute `suffixVars[i] = allMentionedVars (drop (i + 1) stmts)` in O(N)
-- | so control-flow arms inside `goBlock` avoid O(N^2) tail rescans.
buildSuffixVars :: Array PhpExpr -> Array (Set String)
buildSuffixVars stmts =
  let
    step stmt acc = case A.head acc of
      Nothing -> [ allMentionedVars [ stmt ], Set.empty ]
      Just tailVars -> A.cons (Set.union (allMentionedVars [ stmt ]) tailVars) acc
  in
    A.drop 1 (foldr step [] stmts)

goBlock :: CallCtx -> Set String -> Int -> Array PhpExpr -> RewriteResult
goBlock ctx outside nid stmts = go outside nid 0 stmts [] Set.empty
  where
  suffixVars = buildSuffixVars stmts
  go out curId idx xs acc used = case A.uncons xs of
    Nothing -> { stmts: acc, nextId: curId, used }
    Just { head: stmt, tail: rest } ->
      let
        restVars = fromMaybe Set.empty (A.index suffixVars idx)
        usedVars = Set.union out restVars
        step = rewriteStep ctx out restVars usedVars curId stmt rest
        out' = Set.union out (allMentionedVars step.stmts)
      in
        go out' step.nextId (idx + 1) step.rest (acc <> step.stmts) (Set.union used step.used)

rewriteStep
  :: CallCtx
  -> Set String
  -> Set String
  -> Set String
  -> Int
  -> PhpExpr
  -> Array PhpExpr
  -> StepOut
rewriteStep ctx outside restVars usedVars nid stmt rest = case stmt of
  -- Pattern A: `$v = f(args...)` where `$v` is strictly local to `rest`,
  -- projected at least once via `$v->valueI`, and never escapes or is reassigned.
  PhpAssign v rhs
    | not (isOutParamName v)
    , not (Set.member v outside)
    , Just { target, callArgs } <- matchTargetCall ctx.ns ctx.localToId ctx.targets rhs
    , not (A.null rest)
    , hasProjectedRead v target.sig.numFields rest
    , isOnlyProjectedIn v target.sig.numFields rest ->
        emitPatternA usedVars v target (rewriteArgs ctx nid callArgs) rest
  -- Pattern B1: `$v = (f(args...))->valueI`
  PhpAssign v (PhpPropertyAccess callExpr prop)
    | Just { target, callArgs } <- matchTargetCall ctx.ns ctx.localToId ctx.targets callExpr
    , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
        emitPatternB1 usedVars v target idx (rewriteArgs ctx nid callArgs) rest
  -- Pattern B2: `$v = fn((f(args...))->valueI, restArgs...)` where `fn` is side-effect-free lookup
  PhpAssign v (PhpCall callee cArgs)
    | isPureCalleeExpr callee
    , Just { head: PhpPropertyAccess callExpr prop, tail: otherCArgs } <- A.uncons cArgs
    , Just { target, callArgs } <- matchTargetCall ctx.ns ctx.localToId ctx.targets callExpr
    , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
        let
          rArgs = rewriteArgs ctx nid callArgs
          rOther = rewriteArgs ctx rArgs.nextId otherCArgs
        in
          emitPatternB2 usedVars v callee target idx rArgs rOther rest
  PhpReturn (PhpPropertyAccess callExpr prop)
    | Just { target, callArgs } <- matchTargetCall ctx.ns ctx.localToId ctx.targets callExpr
    , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
        emitReturnProj usedVars target idx (rewriteArgs ctx nid callArgs) rest
  PhpIf cond t e -> rewriteIfCall ctx outside restVars nid cond t e rest
  PhpWhile cond b -> rewriteWhileCall ctx outside restVars nid cond b rest
  PhpTryCatch t errVar c -> rewriteTryCatchCall ctx outside restVars nid t errVar c rest
  PhpSwitch subj cases def -> rewriteSwitchCall ctx outside restVars nid subj cases def rest
  other ->
    let
      r = rewriteExprWith ctx nid other
    in
      { stmts: [ r.expr ], rest, nextId: r.nextId, used: r.used }

rewriteIfCall
  :: CallCtx
  -> Set String
  -> Set String
  -> Int
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> StepOut
rewriteIfCall ctx outside restVars nid cond t e rest =
  let
    rc = rewriteExprWith ctx nid cond
    condVars = allMentionedVars [ rc.expr ]
    tOutside = Set.union outside (Set.union condVars (Set.union (allMentionedVars e) restVars))
    eOutside = Set.union outside (Set.union condVars (Set.union (allMentionedVars t) restVars))
    rt = goBlock ctx tOutside rc.nextId t
    re = goBlock ctx eOutside rt.nextId e
  in
    { stmts: [ PhpIf rc.expr rt.stmts re.stmts ]
    , rest
    , nextId: re.nextId
    , used: Set.union rc.used (Set.union rt.used re.used)
    }

rewriteWhileCall
  :: CallCtx
  -> Set String
  -> Set String
  -> Int
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> StepOut
rewriteWhileCall ctx outside restVars nid cond b rest =
  let
    rc = rewriteExprWith ctx nid cond
    bOutside = Set.union outside (Set.union (allMentionedVars [ rc.expr ]) restVars)
    rb = goBlock ctx bOutside rc.nextId b
  in
    { stmts: [ PhpWhile rc.expr rb.stmts ]
    , rest
    , nextId: rb.nextId
    , used: Set.union rc.used rb.used
    }

rewriteTryCatchCall
  :: CallCtx
  -> Set String
  -> Set String
  -> Int
  -> Array PhpExpr
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
  -> StepOut
rewriteTryCatchCall ctx outside restVars nid t errVar c rest =
  let
    tOutside = Set.union outside (Set.insert errVar (Set.union (allMentionedVars c) restVars))
    cOutside = Set.union outside (Set.insert errVar (Set.union (allMentionedVars t) restVars))
    rt = goBlock ctx tOutside nid t
    rc = goBlock ctx cOutside rt.nextId c
  in
    { stmts: [ PhpTryCatch rt.stmts errVar rc.stmts ]
    , rest
    , nextId: rc.nextId
    , used: Set.union rt.used rc.used
    }

rewriteSwitchCall
  :: CallCtx
  -> Set String
  -> Set String
  -> Int
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> Array PhpExpr
  -> StepOut
rewriteSwitchCall ctx outside restVars nid subj cases def rest =
  let
    rs = rewriteExprWith ctx nid subj
    baseOutside = Set.union outside (Set.union (allMentionedVars [ rs.expr ]) restVars)
    allCaseVars = A.mapWithIndex (\i c -> Tuple i (allMentionedVars c.stmts)) cases
    defVars = case def of
      Just d -> allMentionedVars d
      Nothing -> Set.empty
    otherVarsExcept idx =
      foldl (\s (Tuple i vs) -> if i == idx then s else Set.union s vs) defVars allCaseVars
    rc = foldl
      ( \a (Tuple idx c) ->
          let
            rb = goBlock ctx (Set.union baseOutside (otherVarsExcept idx)) a.nextId c.stmts
          in
            { cases: A.snoc a.cases (c { stmts = rb.stmts })
            , nextId: rb.nextId
            , used: Set.union a.used rb.used
            }
      )
      { cases: [], nextId: rs.nextId, used: rs.used }
      (A.mapWithIndex Tuple cases)
    rd = case def of
      Just d ->
        let
          dOutside = foldl (\s (Tuple _ vs) -> Set.union s vs) baseOutside allCaseVars
          rb = goBlock ctx dOutside rc.nextId d
        in
          { def: Just rb.stmts, nextId: rb.nextId, used: Set.union rc.used rb.used }
      Nothing -> { def: Nothing, nextId: rc.nextId, used: rc.used }
  in
    { stmts: [ PhpSwitch rs.expr rc.cases rd.def ], rest, nextId: rd.nextId, used: rd.used }

rewriteArgs :: CallCtx -> Int -> Array PhpExpr -> RewrittenArgs
rewriteArgs ctx nid args =
  let
    Tuple args' st = runState (traverse (rewriteExprM ctx) args) { nextId: nid, used: Set.empty }
  in
    { args: args', nextId: st.nextId, used: st.used }

rewriteInExpr
  :: Array String -> Map String String -> Map String UnboxTarget -> Int -> PhpExpr -> ExprResult
rewriteInExpr ns localToId targets = rewriteExprWith { ns, localToId, targets }

rewriteExprWith :: CallCtx -> Int -> PhpExpr -> ExprResult
rewriteExprWith ctx nid expr =
  let
    Tuple expr' st = runState (rewriteExprM ctx expr) { nextId: nid, used: Set.empty }
  in
    { expr: expr', nextId: st.nextId, used: st.used }

rewriteExprM :: CallCtx -> PhpExpr -> State ExprState PhpExpr
rewriteExprM ctx = go
  where
  goClosure mk caps args ret body = do
    st <- get
    let
      outside = Set.fromFoldable (map _.name args <> map stripRef caps)
      r = goBlock ctx outside st.nextId body
    modify_ (\s -> { nextId: r.nextId, used: Set.union s.used r.used })
    pure (mk caps args ret r.stmts)

  go = case _ of
    PhpFunction caps args ret body -> goClosure PhpFunction caps args ret body
    PhpCompactFunction caps args ret body -> goClosure PhpCompactFunction caps args ret body
    PhpAssign v rhs -> PhpAssign v <$> go rhs
    PhpAssignExpr lhs rhs -> PhpAssignExpr <$> go lhs <*> go rhs
    PhpReturn e -> PhpReturn <$> go e
    PhpCall fn args -> PhpCall <$> go fn <*> traverse go args
    PhpNamedCall name args -> PhpNamedCall name <$> traverse go args
    PhpDirectCall name args -> PhpDirectCall name <$> traverse go args
    PhpNew cls args -> PhpNew cls <$> traverse go args
    PhpArray args -> PhpArray <$> traverse go args
    PhpAssocArray props ->
      PhpAssocArray <$> traverse (\p -> (\v -> p { value = v }) <$> go p.value) props
    PhpPropertyAccess e p -> (\e' -> PhpPropertyAccess e' p) <$> go e
    PhpRecordAccess e p -> (\e' -> PhpRecordAccess e' p) <$> go e
    PhpArrayIndex a i -> PhpArrayIndex <$> go a <*> go i
    PhpBinOp op l r -> PhpBinOp op <$> go l <*> go r
    PhpUnaryOp op e -> PhpUnaryOp op <$> go e
    PhpInstanceOf e cls -> (\e' -> PhpInstanceOf e' cls) <$> go e
    PhpClone e -> PhpClone <$> go e
    PhpTernary c t e -> PhpTernary <$> go c <*> go t <*> go e
    PhpMatch s cs d ->
      PhpMatch <$> go s
        <*> traverse (\c -> { val: _, body: _ } <$> go c.val <*> go c.body) cs
        <*> go d
    PhpThrow e -> PhpThrow <$> go e
    other -> pure other
