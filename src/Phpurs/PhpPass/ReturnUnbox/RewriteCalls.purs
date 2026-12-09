-- | Non-escaping call-site rewriting (statement patterns and expression
-- | recursion) for `Phpurs.PhpPass.ReturnUnbox`.
module Phpurs.PhpPass.ReturnUnbox.RewriteCalls
  ( rewriteCallStmts
  , rewriteInExpr
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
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
  , stripRef
  , varsInStmt
  , varsInStmts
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

rewriteCallStmts
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> Set String
  -> Int
  -> Array PhpExpr
  -> RewriteResult
rewriteCallStmts ns localToId targets = goBlock { ns, localToId, targets }

goBlock :: CallCtx -> Set String -> Int -> Array PhpExpr -> RewriteResult
goBlock ctx outside nid stmts = go outside nid stmts [] Set.empty
  where
  go out curId xs acc used = case A.uncons xs of
    Nothing -> { stmts: acc, nextId: curId, used }
    Just { head: stmt, tail: rest } ->
      let
        step = rewriteStep ctx out curId stmt rest
        out' = Set.union out (varsInStmts step.stmts)
      in
        go out' step.nextId step.rest (acc <> step.stmts) (Set.union used step.used)

rewriteStep :: CallCtx -> Set String -> Int -> PhpExpr -> Array PhpExpr -> StepOut
rewriteStep ctx outside nid stmt rest = case stmt of
  -- Pattern A: `$v = f(args...)` where `$v` is strictly local to `rest`,
  -- projected at least once via `$v->valueI`, and never escapes or is reassigned.
  PhpAssign v rhs
    | not (isOutParamName v)
    , not (Set.member v outside)
    , Just { target, callArgs } <- matchTargetCall ctx.ns ctx.localToId ctx.targets rhs
    , not (A.null rest)
    , hasProjectedRead v target.sig.numFields rest
    , isOnlyProjectedIn v target.sig.numFields rest ->
        emitPatternA v target (rewriteArgs ctx nid callArgs) rest
  -- Pattern B1: `$v = (f(args...))->valueI`
  PhpAssign v (PhpPropertyAccess callExpr prop)
    | Just { target, callArgs } <- matchTargetCall ctx.ns ctx.localToId ctx.targets callExpr
    , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
        emitPatternB1 v target idx (rewriteArgs ctx nid callArgs) rest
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
          emitPatternB2 v callee target idx rArgs rOther rest
  PhpReturn (PhpPropertyAccess callExpr prop)
    | Just { target, callArgs } <- matchTargetCall ctx.ns ctx.localToId ctx.targets callExpr
    , Just idx <- parseValueFieldIndex prop target.sig.numFields ->
        emitReturnProj target idx (rewriteArgs ctx nid callArgs) rest
  PhpIf cond t e -> rewriteIfCall ctx outside nid cond t e rest
  PhpWhile cond b -> rewriteWhileCall ctx outside nid cond b rest
  PhpTryCatch t errVar c -> rewriteTryCatchCall ctx outside nid t errVar c rest
  PhpSwitch subj cases def -> rewriteSwitchCall ctx outside nid subj cases def rest
  other ->
    let
      r = rewriteExprWith ctx nid other
    in
      { stmts: [ r.expr ], rest, nextId: r.nextId, used: r.used }

rewriteIfCall
  :: CallCtx
  -> Set String
  -> Int
  -> PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
  -> StepOut
rewriteIfCall ctx outside nid cond t e rest =
  let
    rc = rewriteExprWith ctx nid cond
    restVars = varsInStmts rest
    condVars = varsInStmt rc.expr
    tOutside = Set.union outside (Set.union condVars (Set.union (varsInStmts e) restVars))
    eOutside = Set.union outside (Set.union condVars (Set.union (varsInStmts t) restVars))
    rt = goBlock ctx tOutside rc.nextId t
    re = goBlock ctx eOutside rt.nextId e
  in
    { stmts: [ PhpIf rc.expr rt.stmts re.stmts ]
    , rest
    , nextId: re.nextId
    , used: Set.union rc.used (Set.union rt.used re.used)
    }

rewriteWhileCall
  :: CallCtx -> Set String -> Int -> PhpExpr -> Array PhpExpr -> Array PhpExpr -> StepOut
rewriteWhileCall ctx outside nid cond b rest =
  let
    rc = rewriteExprWith ctx nid cond
    bOutside = Set.union outside (Set.union (varsInStmt rc.expr) (varsInStmts rest))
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
  -> Int
  -> Array PhpExpr
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
  -> StepOut
rewriteTryCatchCall ctx outside nid t errVar c rest =
  let
    restVars = varsInStmts rest
    tOutside = Set.union outside (Set.insert errVar (Set.union (varsInStmts c) restVars))
    cOutside = Set.union outside (Set.insert errVar (Set.union (varsInStmts t) restVars))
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
  -> Int
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> Array PhpExpr
  -> StepOut
rewriteSwitchCall ctx outside nid subj cases def rest =
  let
    rs = rewriteExprWith ctx nid subj
    baseOutside = Set.union outside (Set.union (varsInStmt rs.expr) (varsInStmts rest))
    allCaseVars = A.mapWithIndex (\i c -> Tuple i (varsInStmts c.stmts)) cases
    defVars = case def of
      Just d -> varsInStmts d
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
    r = rewriteExprArr ctx nid args
  in
    { args: r.exprs, nextId: r.nextId, used: r.used }

rewriteInExpr
  :: Array String -> Map String String -> Map String UnboxTarget -> Int -> PhpExpr -> ExprResult
rewriteInExpr ns localToId targets = rewriteExprWith { ns, localToId, targets }

rewriteExprWith :: CallCtx -> Int -> PhpExpr -> ExprResult
rewriteExprWith ctx nid = case _ of
  PhpFunction caps args ret body ->
    let
      outside = Set.fromFoldable (map _.name args <> map stripRef caps)
      r = goBlock ctx outside nid body
    in
      { expr: PhpFunction caps args ret r.stmts, nextId: r.nextId, used: r.used }
  PhpCompactFunction caps args ret body ->
    let
      outside = Set.fromFoldable (map _.name args <> map stripRef caps)
      r = goBlock ctx outside nid body
    in
      { expr: PhpCompactFunction caps args ret r.stmts, nextId: r.nextId, used: r.used }
  PhpAssign v rhs -> mapExpr (PhpAssign v) (rewriteExprWith ctx nid rhs)
  PhpAssignExpr lhs rhs -> rewriteTwo ctx PhpAssignExpr nid lhs rhs
  PhpReturn e -> mapExpr PhpReturn (rewriteExprWith ctx nid e)
  PhpCall fn args ->
    let
      rf = rewriteExprWith ctx nid fn
      ra = rewriteExprArr ctx rf.nextId args
    in
      { expr: PhpCall rf.expr ra.exprs, nextId: ra.nextId, used: Set.union rf.used ra.used }
  PhpNamedCall name args -> rewriteList ctx (PhpNamedCall name) nid args
  PhpDirectCall name args -> rewriteList ctx (PhpDirectCall name) nid args
  PhpNew cls args -> rewriteList ctx (PhpNew cls) nid args
  PhpArray args -> rewriteList ctx PhpArray nid args
  PhpAssocArray props -> rewriteAssocProps ctx nid props
  PhpPropertyAccess e p -> mapExpr (\e' -> PhpPropertyAccess e' p) (rewriteExprWith ctx nid e)
  PhpRecordAccess e p -> mapExpr (\e' -> PhpRecordAccess e' p) (rewriteExprWith ctx nid e)
  PhpArrayIndex a i -> rewriteTwo ctx PhpArrayIndex nid a i
  PhpBinOp op l r -> rewriteTwo ctx (PhpBinOp op) nid l r
  PhpUnaryOp op e -> mapExpr (PhpUnaryOp op) (rewriteExprWith ctx nid e)
  PhpInstanceOf e cls -> mapExpr (\e' -> PhpInstanceOf e' cls) (rewriteExprWith ctx nid e)
  PhpClone e -> mapExpr PhpClone (rewriteExprWith ctx nid e)
  PhpTernary c t e ->
    let
      rc = rewriteExprWith ctx nid c
      rt = rewriteExprWith ctx rc.nextId t
      re = rewriteExprWith ctx rt.nextId e
    in
      { expr: PhpTernary rc.expr rt.expr re.expr
      , nextId: re.nextId
      , used: Set.union rc.used (Set.union rt.used re.used)
      }
  PhpThrow e -> mapExpr PhpThrow (rewriteExprWith ctx nid e)
  other -> { expr: other, nextId: nid, used: Set.empty }

mapExpr :: (PhpExpr -> PhpExpr) -> ExprResult -> ExprResult
mapExpr f r = r { expr = f r.expr }

rewriteTwo :: CallCtx -> (PhpExpr -> PhpExpr -> PhpExpr) -> Int -> PhpExpr -> PhpExpr -> ExprResult
rewriteTwo ctx build nid a b =
  let
    ra = rewriteExprWith ctx nid a
    rb = rewriteExprWith ctx ra.nextId b
  in
    { expr: build ra.expr rb.expr, nextId: rb.nextId, used: Set.union ra.used rb.used }

rewriteList :: CallCtx -> (Array PhpExpr -> PhpExpr) -> Int -> Array PhpExpr -> ExprResult
rewriteList ctx build nid xs =
  let
    ra = rewriteExprArr ctx nid xs
  in
    { expr: build ra.exprs, nextId: ra.nextId, used: ra.used }

rewriteExprArr
  :: CallCtx
  -> Int
  -> Array PhpExpr
  -> { exprs :: Array PhpExpr, nextId :: Int, used :: Set String }
rewriteExprArr ctx nid = foldl step { exprs: [], nextId: nid, used: Set.empty }
  where
  step a x =
    let
      r = rewriteExprWith ctx a.nextId x
    in
      { exprs: A.snoc a.exprs r.expr, nextId: r.nextId, used: Set.union a.used r.used }

rewriteAssocProps
  :: CallCtx -> Int -> Array { key :: String, value :: PhpExpr } -> ExprResult
rewriteAssocProps ctx nid props =
  let
    rp = foldl step { props: [], nextId: nid, used: Set.empty } props
  in
    { expr: PhpAssocArray rp.props, nextId: rp.nextId, used: rp.used }
  where
  step a p =
    let
      r = rewriteExprWith ctx a.nextId p.value
    in
      { props: A.snoc a.props (p { value = r.expr })
      , nextId: r.nextId
      , used: Set.union a.used r.used
      }
