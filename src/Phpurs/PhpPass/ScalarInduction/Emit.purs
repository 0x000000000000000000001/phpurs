-- | Guarded closed-form code emission for `Phpurs.PhpPass.ScalarInduction`.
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
import Phpurs.PhpAst.Traversal (mapChildren)

data ExitSpec = ExitSpec
  { iv :: String
  , step :: Int
  , bound :: PhpExpr
  , condGuard :: PhpExpr
  , tripExpr :: PhpExpr
  , ivFinal :: PhpExpr
  , ivLast :: PhpExpr
  }

data VarRule
  = LinearAdd String PhpExpr
  | LinearSub String PhpExpr
  | ArithSeries String Boolean
  | FilteredSeries String Boolean Int Int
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
  -> Array PhpExpr
  -> { existing :: Set String, emitted :: Array PhpExpr, afterLoop :: Array PhpExpr }
emitClosedForm existing lbl exitIf (ExitSpec spec) rules loopBody afterLoop =
  let
    kVar = freshName existing "__si_k_" 0
    ivfVar = freshName (Set.insert kVar existing) "__si_ivf_" 0
    ivlVar = freshName (Set.insert ivfVar (Set.insert kVar existing)) "__si_ivl_" 0
    used0 = Set.union existing (Set.fromFoldable [ kVar, ivfVar, ivlVar ])
    baseGuards =
      [ isIntCall (PhpVar spec.iv)
      , isIntCall spec.bound
      , spec.condGuard
      , isIntCall (PhpAssign kVar spec.tripExpr)
      , isIntCall (PhpAssign ivfVar spec.ivFinal)
      , isIntCall (PhpAssign ivlVar spec.ivLast)
      ]
    built = foldl (buildRule spec.iv spec.step (PhpVar kVar) (PhpVar ivlVar))
      { guards: baseGuards, assigns: [ PhpAssign spec.iv (PhpVar ivfVar) ], used: used0, idx: 0 }
      rules
    exitBody = case exitIf of
      PhpIf _ body [] -> body
      _ -> []
    fastIf = PhpIf (andAll built.guards) (built.assigns <> exitBody) []
    emitted = [ exitIf, fastIf, PhpLabel lbl ] <> loopBody
  in
    { existing: built.used, emitted, afterLoop }

buildRule :: String -> Int -> PhpExpr -> PhpExpr -> BuildState -> VarRule -> BuildState
buildRule iv step kExpr ivlExpr st = case _ of
  LinearAdd v (PhpInt 1) -> emitSimpleLinear st v "+" kExpr
  LinearSub v (PhpInt 1) -> emitSimpleLinear st v "-" kExpr
  LinearAdd v delta -> emitScaledLinear st v "+" kExpr delta
  LinearSub v delta -> emitScaledLinear st v "-" kExpr delta
  ArithSeries v isAdd -> emitSeries st iv v isAdd kExpr ivlExpr
  FilteredSeries v isAdd modulus residue ->
    emitFilteredSeries st iv step v isAdd modulus residue ivlExpr
  LastWrite v rhs ->
    st { assigns = A.snoc st.assigns (PhpAssign v (substOneVar iv ivlExpr rhs)) }

emitSimpleLinear :: BuildState -> String -> String -> PhpExpr -> BuildState
emitSimpleLinear st v op kExpr =
  let
    resVar = freshName st.used ("__si_v_" <> show st.idx <> "_") 0
  in
    st
      { guards = st.guards
          <> [ isIntCall (PhpVar v), isIntCall (PhpAssign resVar (PhpBinOp op (PhpVar v) kExpr)) ]
      , assigns = A.snoc st.assigns (PhpAssign v (PhpVar resVar))
      , used = Set.insert resVar st.used
      , idx = st.idx + 1
      }

emitScaledLinear :: BuildState -> String -> String -> PhpExpr -> PhpExpr -> BuildState
emitScaledLinear st v op kExpr delta =
  let
    prodVar = freshName st.used ("__si_p_" <> show st.idx <> "_") 0
    resVar = freshName (Set.insert prodVar st.used) ("__si_v_" <> show st.idx <> "_") 0
  in
    st
      { guards = st.guards <>
          [ isIntCall (PhpVar v)
          , isIntCall delta
          , isIntCall (PhpAssign prodVar (PhpBinOp "*" kExpr delta))
          , isIntCall (PhpAssign resVar (PhpBinOp op (PhpVar v) (PhpVar prodVar)))
          ]
      , assigns = A.snoc st.assigns (PhpAssign v (PhpVar resVar))
      , used = Set.insert resVar (Set.insert prodVar st.used)
      , idx = st.idx + 1
      }

emitSeries :: BuildState -> String -> String -> Boolean -> PhpExpr -> PhpExpr -> BuildState
emitSeries st iv v isAdd kExpr ivlExpr =
  let
    sumVar = freshName st.used ("__si_s_" <> show st.idx <> "_") 0
    prodVar = freshName (Set.insert sumVar st.used) ("__si_p_" <> show st.idx <> "_") 0
    resVar = freshName (Set.insert prodVar (Set.insert sumVar st.used))
      ("__si_v_" <> show st.idx <> "_")
      0
    halfProd = PhpTernary
      (PhpBinOp "===" (PhpBinOp "&" kExpr (PhpInt 1)) (PhpInt 0))
      (PhpBinOp "*" (PhpNamedCall "\\intdiv" [ kExpr, PhpInt 2 ]) (PhpVar sumVar))
      (PhpBinOp "*" kExpr (PhpNamedCall "\\intdiv" [ PhpVar sumVar, PhpInt 2 ]))
    op = if isAdd then "+" else "-"
  in
    st
      { guards = st.guards <>
          [ isIntCall (PhpVar v)
          , PhpBinOp ">=" (PhpVar iv) (PhpInt 0)
          , PhpBinOp ">=" ivlExpr (PhpInt 0)
          , isIntCall (PhpAssign sumVar (PhpBinOp "+" (PhpVar iv) ivlExpr))
          , isIntCall (PhpAssign prodVar halfProd)
          , isIntCall (PhpAssign resVar (PhpBinOp op (PhpVar v) (PhpVar prodVar)))
          ]
      , assigns = A.snoc st.assigns (PhpAssign v (PhpVar resVar))
      , used = Set.insert resVar (Set.insert prodVar (Set.insert sumVar st.used))
      , idx = st.idx + 1
      }

emitFilteredSeries
  :: BuildState -> String -> Int -> String -> Boolean -> Int -> Int -> PhpExpr -> BuildState
emitFilteredSeries st iv step v isAdd modulus residue ivlExpr =
  let
    pfx = "__si_f" <> show st.idx <> "_"
    firstVar = freshName st.used (pfx <> "fst_") 0
    cntVar = freshName st.used (pfx <> "cnt_") 0
    lastVar = freshName st.used (pfx <> "lst_") 0
    sumVar = freshName st.used (pfx <> "sum_") 0
    halfVar = freshName st.used (pfx <> "hlf_") 0
    resVar = freshName st.used (pfx <> "res_") 0
    loE = if step == 1 then PhpVar iv else ivlExpr
    hiE = if step == 1 then ivlExpr else PhpVar iv
    mE = PhpInt modulus
    rE = PhpInt residue
    offsetE = PhpBinOp "%" (PhpBinOp "+" (PhpBinOp "-" rE (PhpBinOp "%" loE mE)) mE) mE
    firstExpr = PhpBinOp "+" loE offsetE
    cntExpr = PhpBinOp "+" (PhpNamedCall "\\intdiv" [ PhpBinOp "-" hiE (PhpVar firstVar), mE ])
      (PhpInt 1)
    lastExpr = PhpBinOp "+" (PhpVar firstVar)
      (PhpBinOp "*" (PhpBinOp "-" (PhpVar cntVar) (PhpInt 1)) mE)
    halfExpr = PhpTernary
      (PhpBinOp "===" (PhpBinOp "&" (PhpVar cntVar) (PhpInt 1)) (PhpInt 0))
      (PhpBinOp "*" (PhpNamedCall "\\intdiv" [ PhpVar cntVar, PhpInt 2 ]) (PhpVar sumVar))
      (PhpBinOp "*" (PhpVar cntVar) (PhpNamedCall "\\intdiv" [ PhpVar sumVar, PhpInt 2 ]))
    op = if isAdd then "+" else "-"
    nonEmptyGuard = andAll
      [ isIntCall (PhpAssign cntVar cntExpr)
      , isIntCall (PhpAssign lastVar lastExpr)
      , isIntCall (PhpAssign sumVar (PhpBinOp "+" (PhpVar firstVar) (PhpVar lastVar)))
      , isIntCall (PhpAssign halfVar halfExpr)
      , isIntCall (PhpAssign resVar (PhpBinOp op (PhpVar v) (PhpVar halfVar)))
      ]
    branchGuard = PhpTernary
      (PhpBinOp ">" (PhpVar firstVar) hiE)
      (isIntCall (PhpAssign resVar (PhpVar v)))
      nonEmptyGuard
    used' = Set.union st.used
      (Set.fromFoldable [ firstVar, cntVar, lastVar, sumVar, halfVar, resVar ])
  in
    st
      { guards = st.guards <>
          [ isIntCall (PhpVar v)
          , PhpBinOp ">=" loE (PhpInt 0)
          , PhpBinOp ">=" hiE loE
          , isIntCall (PhpAssign firstVar firstExpr)
          , branchGuard
          ]
      , assigns = A.snoc st.assigns (PhpAssign v (PhpVar resVar))
      , used = used'
      , idx = st.idx + 1
      }

isIntCall :: PhpExpr -> PhpExpr
isIntCall e = PhpNamedCall "\\is_int" [ e ]

andAll :: Array PhpExpr -> PhpExpr
andAll exprs = case A.uncons exprs of
  Nothing -> PhpBoolean true
  Just { head, tail } -> foldl (PhpBinOp "&&") head tail

freshName :: Set String -> String -> Int -> String
freshName used prefix n =
  let
    cand = prefix <> show n
  in
    if Set.member cand used then freshName used prefix (n + 1) else cand

substOneVar :: String -> PhpExpr -> PhpExpr -> PhpExpr
substOneVar target rep = go
  where
  go = case _ of
    PhpVar v | v == target -> rep
    e@(PhpFunction _ _ _ _) -> e
    e@(PhpCompactFunction _ _ _ _) -> e
    other -> mapChildren go other
