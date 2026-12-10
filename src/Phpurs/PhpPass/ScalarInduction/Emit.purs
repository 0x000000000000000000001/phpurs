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
    built = foldl (buildRule spec.iv (PhpVar kVar) (PhpVar ivlVar))
      { guards: baseGuards, assigns: [ PhpAssign spec.iv (PhpVar ivfVar) ], used: used0, idx: 0 }
      rules
    exitBody = case exitIf of
      PhpIf _ body [] -> body
      _ -> []
    fastIf = PhpIf (andAll built.guards) (built.assigns <> exitBody) []
    emitted = [ exitIf, fastIf, PhpLabel lbl ] <> loopBody
  in
    { existing: built.used, emitted, afterLoop }

buildRule :: String -> PhpExpr -> PhpExpr -> BuildState -> VarRule -> BuildState
buildRule iv kExpr ivlExpr st = case _ of
  LinearAdd v (PhpInt 1) -> emitSimpleLinear st v "+" kExpr
  LinearSub v (PhpInt 1) -> emitSimpleLinear st v "-" kExpr
  LinearAdd v delta -> emitScaledLinear st v "+" kExpr delta
  LinearSub v delta -> emitScaledLinear st v "-" kExpr delta
  ArithSeries v isAdd -> emitSeries st iv v isAdd kExpr ivlExpr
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
