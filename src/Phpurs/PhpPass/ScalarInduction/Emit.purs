-- | Guarded closed-form code emission for `Phpurs.PhpPass.ScalarInduction`.
-- |
-- | Overflow safety invariant: every intermediate arithmetic step is evaluated
-- | via an inline assignment inside a `\is_int($__si_* = <expr>)` short-circuit
-- | conjunction before mutating any loop variable. In PHP, 64-bit integer
-- | overflow silently promotes to `float`, so `\is_int(...)` immediately aborts
-- | the guard and falls through untouched to the original TCO loop.
module Phpurs.PhpPass.ScalarInduction.Emit
  ( ExitSpec(..)
  , VarRule(..)
  , emitClosedForm
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (freshLocalName, substLocalVar)

data ExitSpec = ExitSpec
  { iv :: String
  , step :: Int
  , ivWrapped :: Boolean
  , bound :: PhpExpr
  , condGuard :: PhpExpr
  , tripExpr :: PhpExpr
  , ivFinal :: PhpExpr
  , ivLast :: PhpExpr
  }

data VarRule
  = LinearAdd String PhpExpr Boolean
  | LinearSub String PhpExpr Boolean
  | ArithSeries String Boolean Boolean
  | FilteredSeries String Boolean Int Int Boolean
  | LastWrite String PhpExpr

type BuildState =
  { guards :: Array PhpExpr
  , assigns :: Array PhpExpr
  , used :: Set String
  , idx :: Int
  }

emitClosedForm
  :: Set String
  -> String
  -> PhpExpr
  -> ExitSpec
  -> Array VarRule
  -> Array PhpExpr
  -> { existing :: Set String, emitted :: Array PhpExpr }
emitClosedForm existing lbl exitIf (ExitSpec spec) rules loopBody =
  let
    kVar = freshLocalName existing "__si_k_"
    used1 = Set.insert kVar existing
    ivfVar = freshLocalName used1 "__si_ivf_"
    used2 = Set.insert ivfVar used1
    ivlVar = freshLocalName used2 "__si_ivl_"
    used0 = Set.insert ivlVar used2
    ivRangeGuards =
      if spec.ivWrapped then
        [ inInt32Range (PhpVar spec.iv)
        , inInt32Range spec.bound
        , inInt32Range (PhpVar ivfVar)
        ]
      else []
    baseGuards =
      [ isIntCall (PhpVar spec.iv)
      , isIntCall spec.bound
      , spec.condGuard
      , isIntCall (PhpAssign kVar spec.tripExpr)
      , isIntCall (PhpAssign ivfVar spec.ivFinal)
      , isIntCall (PhpAssign ivlVar spec.ivLast)
      ] <> ivRangeGuards
    built = foldl (buildRule spec.iv spec.step (PhpVar kVar) (PhpVar ivlVar))
      { guards: baseGuards, assigns: [ PhpAssign spec.iv (PhpVar ivfVar) ], used: used0, idx: 0 }
      rules
    exitBody = case exitIf of
      PhpIf _ body [] -> body
      _ -> []
    fastIf = PhpIf (andAll built.guards) (built.assigns <> exitBody) []
    emitted = [ exitIf, fastIf, PhpLabel lbl ] <> loopBody
  in
    { existing: built.used, emitted }

buildRule :: String -> Int -> PhpExpr -> PhpExpr -> BuildState -> VarRule -> BuildState
buildRule iv step kExpr ivlExpr st = case _ of
  LinearAdd v (PhpInt 1) wrapped -> emitSimpleLinear st v "+" kExpr wrapped
  LinearSub v (PhpInt 1) wrapped -> emitSimpleLinear st v "-" kExpr wrapped
  LinearAdd v delta wrapped -> emitScaledLinear st v "+" kExpr delta wrapped
  LinearSub v delta wrapped -> emitScaledLinear st v "-" kExpr delta wrapped
  ArithSeries v isAdd wrapped -> emitSeries st iv v isAdd kExpr ivlExpr wrapped
  FilteredSeries v isAdd modulus residue wrapped ->
    emitFilteredSeries st iv step v isAdd modulus residue ivlExpr wrapped
  LastWrite v rhs ->
    st { assigns = A.snoc st.assigns (PhpAssign v (substLocalVar iv ivlExpr rhs)) }

finalResultExpr :: Boolean -> String -> PhpExpr
finalResultExpr wrapped resVar =
  if wrapped then PhpBinOp ">>" (PhpBinOp "<<" (PhpVar resVar) (PhpInt 32)) (PhpInt 32)
  else PhpVar resVar

inInt32Range :: PhpExpr -> PhpExpr
inInt32Range e =
  PhpBinOp "&&" (PhpBinOp ">=" e (PhpInt bottom)) (PhpBinOp "<=" e (PhpInt top))

emitSimpleLinear :: BuildState -> String -> String -> PhpExpr -> Boolean -> BuildState
emitSimpleLinear st v op kExpr wrapped =
  let
    resVar = freshLocalName st.used ("__si_v_" <> show st.idx <> "_")
  in
    st
      { guards = st.guards
          <> [ isIntCall (PhpVar v), isIntCall (PhpAssign resVar (PhpBinOp op (PhpVar v) kExpr)) ]
      , assigns = A.snoc st.assigns (PhpAssign v (finalResultExpr wrapped resVar))
      , used = Set.insert resVar st.used
      , idx = st.idx + 1
      }

emitScaledLinear :: BuildState -> String -> String -> PhpExpr -> PhpExpr -> Boolean -> BuildState
emitScaledLinear st v op kExpr delta wrapped =
  let
    prodVar = freshLocalName st.used ("__si_p_" <> show st.idx <> "_")
    used1 = Set.insert prodVar st.used
    resVar = freshLocalName used1 ("__si_v_" <> show st.idx <> "_")
  in
    st
      { guards = st.guards <>
          [ isIntCall (PhpVar v)
          , isIntCall delta
          , isIntCall (PhpAssign prodVar (PhpBinOp "*" kExpr delta))
          , isIntCall (PhpAssign resVar (PhpBinOp op (PhpVar v) (PhpVar prodVar)))
          ]
      , assigns = A.snoc st.assigns (PhpAssign v (finalResultExpr wrapped resVar))
      , used = Set.insert resVar used1
      , idx = st.idx + 1
      }

halfSeriesProd :: PhpExpr -> String -> PhpExpr
halfSeriesProd countExpr sumVar =
  PhpTernary
    (PhpBinOp "===" (PhpBinOp "&" countExpr (PhpInt 1)) (PhpInt 0))
    (PhpBinOp "*" (PhpNamedCall "\\intdiv" [ countExpr, PhpInt 2 ]) (PhpVar sumVar))
    (PhpBinOp "*" countExpr (PhpNamedCall "\\intdiv" [ PhpVar sumVar, PhpInt 2 ]))

emitSeries
  :: BuildState -> String -> String -> Boolean -> PhpExpr -> PhpExpr -> Boolean -> BuildState
emitSeries st iv v isAdd kExpr ivlExpr wrapped =
  let
    sumVar = freshLocalName st.used ("__si_s_" <> show st.idx <> "_")
    used1 = Set.insert sumVar st.used
    prodVar = freshLocalName used1 ("__si_p_" <> show st.idx <> "_")
    used2 = Set.insert prodVar used1
    resVar = freshLocalName used2 ("__si_v_" <> show st.idx <> "_")
    op = if isAdd then "+" else "-"
  in
    st
      { guards = st.guards <>
          [ isIntCall (PhpVar v)
          , PhpBinOp ">=" (PhpVar iv) (PhpInt 0)
          , PhpBinOp ">=" ivlExpr (PhpInt 0)
          , isIntCall (PhpAssign sumVar (PhpBinOp "+" (PhpVar iv) ivlExpr))
          , isIntCall (PhpAssign prodVar (halfSeriesProd kExpr sumVar))
          , isIntCall (PhpAssign resVar (PhpBinOp op (PhpVar v) (PhpVar prodVar)))
          ]
      , assigns = A.snoc st.assigns (PhpAssign v (finalResultExpr wrapped resVar))
      , used = Set.insert resVar used2
      , idx = st.idx + 1
      }

allocFilteredVars
  :: Set String
  -> String
  -> { firstVar :: String
     , cntVar :: String
     , lastVar :: String
     , sumVar :: String
     , halfVar :: String
     , resVar :: String
     , used :: Set String
     }
allocFilteredVars used0 pfx =
  let
    firstVar = freshLocalName used0 (pfx <> "fst_")
    u1 = Set.insert firstVar used0
    cntVar = freshLocalName u1 (pfx <> "cnt_")
    u2 = Set.insert cntVar u1
    lastVar = freshLocalName u2 (pfx <> "lst_")
    u3 = Set.insert lastVar u2
    sumVar = freshLocalName u3 (pfx <> "sum_")
    u4 = Set.insert sumVar u3
    halfVar = freshLocalName u4 (pfx <> "hlf_")
    u5 = Set.insert halfVar u4
    resVar = freshLocalName u5 (pfx <> "res_")
  in
    { firstVar, cntVar, lastVar, sumVar, halfVar, resVar, used: Set.insert resVar u5 }

emitFilteredSeries
  :: BuildState
  -> String
  -> Int
  -> String
  -> Boolean
  -> Int
  -> Int
  -> PhpExpr
  -> Boolean
  -> BuildState
emitFilteredSeries st iv step v isAdd modulus residue ivlExpr wrapped =
  let
    vs = allocFilteredVars st.used ("__si_f" <> show st.idx <> "_")
    loE = if step == 1 then PhpVar iv else ivlExpr
    hiE = if step == 1 then ivlExpr else PhpVar iv
    mE = PhpInt modulus
    rE = PhpInt residue
    offsetE = PhpBinOp "%" (PhpBinOp "+" (PhpBinOp "-" rE (PhpBinOp "%" loE mE)) mE) mE
    firstExpr = PhpBinOp "+" loE offsetE
    cntExpr = PhpBinOp "+" (PhpNamedCall "\\intdiv" [ PhpBinOp "-" hiE (PhpVar vs.firstVar), mE ])
      (PhpInt 1)
    lastExpr = PhpBinOp "+" (PhpVar vs.firstVar)
      (PhpBinOp "*" (PhpBinOp "-" (PhpVar vs.cntVar) (PhpInt 1)) mE)
    op = if isAdd then "+" else "-"
    nonEmptyGuard = andAll
      [ isIntCall (PhpAssign vs.cntVar cntExpr)
      , isIntCall (PhpAssign vs.lastVar lastExpr)
      , isIntCall (PhpAssign vs.sumVar (PhpBinOp "+" (PhpVar vs.firstVar) (PhpVar vs.lastVar)))
      , isIntCall (PhpAssign vs.halfVar (halfSeriesProd (PhpVar vs.cntVar) vs.sumVar))
      , isIntCall (PhpAssign vs.resVar (PhpBinOp op (PhpVar v) (PhpVar vs.halfVar)))
      ]
    branchGuard = PhpTernary
      (PhpBinOp ">" (PhpVar vs.firstVar) hiE)
      (isIntCall (PhpAssign vs.resVar (PhpVar v)))
      nonEmptyGuard
    vRangeGuards = if wrapped then [ inInt32Range (PhpVar v) ] else []
  in
    st
      { guards = st.guards
          <> [ isIntCall (PhpVar v), PhpBinOp ">=" loE (PhpInt 0), PhpBinOp ">=" hiE loE ]
          <> vRangeGuards
          <> [ isIntCall (PhpAssign vs.firstVar firstExpr), branchGuard ]
      , assigns = A.snoc st.assigns (PhpAssign v (finalResultExpr wrapped vs.resVar))
      , used = vs.used
      , idx = st.idx + 1
      }

isIntCall :: PhpExpr -> PhpExpr
isIntCall e = PhpNamedCall "\\is_int" [ e ]

andAll :: Array PhpExpr -> PhpExpr
andAll exprs = case A.uncons exprs of
  Nothing -> PhpBoolean true
  Just { head, tail } -> foldl (PhpBinOp "&&") head tail
