-- | Phase C closure-level `Ord` dictionary specialization (including
-- | lexicographic primitive pair comparators) and native/pair ordering
-- | condition synthesis for `Phpurs.PhpPass.OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Pairs
  ( modeOrdCond
  , modeOrdCondNeg
  , specializeClosureOrd
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (stripRef)
import Phpurs.PhpAst.Traversal (localChildren, mapChildren)
import Phpurs.PhpPass.OrdSpec.Support
  ( OrdExtra(..)
  , OrdMode(..)
  , isAssignedInStmts
  , isCapturedInStmts
  , isOrdClass
  , isPureRepeatable
  , matchCompareProp
  , mentionsVarInExpr
  , mentionsVarInStmts
  , nativeCmpCheckExpr
  , ordEQ
  , ordGT
  , ordLT
  , pairCmpSlot
  )

-- | Phase C: specialize closures capturing 1 or 2 `Ord` dictionaries whose
-- | sole usage inside the closure is `(($dict)->{'compare'})($a, $b)` on pure
-- | repeatable operands. Dispatched once when the closure is created.
specializeClosureOrd :: PhpExpr -> PhpExpr
specializeClosureOrd expr = case expr of
  PhpFunction caps args ret body -> specializeFnClosure caps args ret
    (map specializeClosureOrd body)
  other -> mapChildren specializeClosureOrd other

specializeFnClosure
  :: Array String
  -> Array { name :: String, type_ :: String }
  -> String
  -> Array PhpExpr
  -> PhpExpr
specializeFnClosure caps args ret body0
  | A.null args || A.null caps = PhpFunction caps args ret body0
  | otherwise =
      let
        paramNames = Set.fromFoldable (map _.name args)
        specDicts = A.filter
          ( \c ->
              stripRef c == c
                && not (Set.member c paramNames)
                && not (isAssignedInStmts c body0)
                && not (isCapturedInStmts c body0)
                && mentionsVarInStmts c body0
                && onlyUsedAsPureDictCompare c body0
          )
          caps
      in
        if A.length specDicts >= 1 && A.length specDicts <= 2 then
          let
            specSet = Set.fromFoldable specDicts
            fastCaps = A.filter (\c -> not (Set.member c specSet)) caps
            fastBody = map (rewriteDictCompareCalls specSet) body0
            guards = map (\d -> nativeCmpCheckExpr (PhpRecordAccess (PhpVar d) "compare")) specDicts
            cond = case guards of
              [ g0 ] -> g0
              [ g0, g1 ] -> PhpBinOp "&&" g0 g1
              _ -> PhpBoolean false
            fastFn = PhpFunction fastCaps args ret fastBody
            taggedFastFn = case args of
              [ xArg, yArg ]
                | A.null fastCaps
                , A.length specDicts == 2
                , isLexicographicPairBody xArg.name yArg.name fastBody ->
                    PhpBinOp "??=" (PhpGlobalSlot pairCmpSlot) fastFn
              _ -> fastFn
          in
            PhpTernary cond taggedFastFn (PhpFunction caps args ret body0)
        else PhpFunction caps args ret body0

matchDictCompareCall :: String -> PhpExpr -> Maybe { a :: PhpExpr, b :: PhpExpr }
matchDictCompareCall dictVar expr = case expr of
  PhpCall fn [ a, b ] | matchCompareProp fn == Just dictVar -> Just { a, b }
  PhpCall (PhpCall fn [ a ]) [ b ] | matchCompareProp fn == Just dictVar -> Just { a, b }
  _ -> Nothing

onlyUsedAsPureDictCompare :: String -> Array PhpExpr -> Boolean
onlyUsedAsPureDictCompare dictVar = all go
  where
  go expr = case expr of
    PhpVar v -> v /= dictVar
    PhpFunction caps _ _ _ -> not (any (\c -> stripRef c == dictVar) caps)
    PhpCompactFunction caps _ _ _ -> not (any (\c -> stripRef c == dictVar) caps)
    PhpCall _ _ | Just { a, b } <- matchDictCompareCall dictVar expr ->
      isPureRepeatable a && isPureRepeatable b
        && not (mentionsVarInExpr dictVar a)
        && not (mentionsVarInExpr dictVar b)
    other -> all go (localChildren other)

rewriteDictCompareCalls :: Set String -> PhpExpr -> PhpExpr
rewriteDictCompareCalls specSet = go
  where
  go expr = case expr of
    PhpUnaryOp "!" (PhpInstanceOf inner cls)
      | isOrdClass cls
      , Just { a, b } <- matchAnyDictCompare inner ->
          modeOrdCondNeg OrdPrim cls (go a) (go b) NoExtra
    PhpInstanceOf inner cls
      | isOrdClass cls
      , Just { a, b } <- matchAnyDictCompare inner ->
          modeOrdCond OrdPrim Set.empty cls (go a) (go b) NoExtra
    PhpCall _ _ | Just { a, b } <- matchAnyDictCompare expr ->
      let
        a' = go a
        b' = go b
      in
        PhpTernary (PhpBinOp "<" a' b') (PhpRaw (ordLT <> "::$instance"))
          ( PhpTernary (PhpBinOp "===" a' b') (PhpRaw (ordEQ <> "::$instance"))
              (PhpRaw (ordGT <> "::$instance"))
          )
    fn@(PhpFunction _ _ _ _) -> fn
    fn@(PhpCompactFunction _ _ _ _) -> fn
    other -> mapChildren go other

  matchAnyDictCompare expr = case expr of
    PhpCall fn [ a, b ] | isSpecDictCompare fn -> Just { a, b }
    PhpCall (PhpCall fn [ a ]) [ b ] | isSpecDictCompare fn -> Just { a, b }
    _ -> Nothing

  isSpecDictCompare fn = case matchCompareProp fn of
    Just v -> Set.member v specSet
    Nothing -> false

-- | Precondition: `OrdSpec` runs BEFORE `BranchClean`, so `ordTuple` still has
-- | its 6-statement `$__tN = null; if ($cmp0 instanceof EQ) { ... goto lbl; }`
-- | pre-cleaned branch-slot shape here.
isLexicographicPairBody :: String -> String -> Array PhpExpr -> Boolean
isLexicographicPairBody xVar yVar = case _ of
  [ PhpAssign cmp0 rhs0
  , PhpAssign tVar PhpNull
  , PhpIf (PhpInstanceOf (PhpVar cmp0') eqCls)
      [ PhpAssign tVar1 rhs1, PhpGoto lbl ]
      []
  , PhpAssign tVar2 (PhpVar cmp0'')
  , PhpLabel lbl'
  , PhpReturn (PhpVar tVar3)
  ] ->
    cmp0' == cmp0
      && cmp0'' == cmp0
      && eqCls == ordEQ
      && tVar1 == tVar
      && tVar2 == tVar
      && tVar3 == tVar
      && lbl' == lbl
      && isPrimCmpTernary (PhpPropertyAccess (PhpVar xVar) "value0")
        (PhpPropertyAccess (PhpVar yVar) "value0")
        rhs0
      && isPrimCmpTernary (PhpPropertyAccess (PhpVar xVar) "value1")
        (PhpPropertyAccess (PhpVar yVar) "value1")
        rhs1
  _ -> false
  where
  isPrimCmpTernary a b = case _ of
    PhpTernary (PhpBinOp "<" a1 b1) (PhpRaw lt)
      (PhpTernary (PhpBinOp "===" a2 b2) (PhpRaw eq) (PhpRaw gt)) ->
      a1 == a && b1 == b && a2 == a && b2 == b
        && lt == (ordLT <> "::$instance")
        && eq == (ordEQ <> "::$instance")
        && gt == (ordGT <> "::$instance")
    _ -> false

modeOrdCond
  :: OrdMode
  -> Set String
  -> String
  -> PhpExpr
  -> PhpExpr
  -> OrdExtra
  -> PhpExpr
modeOrdCond OrdPrim excluded cls a b _ = nativeOrdCond excluded cls a b
modeOrdCond OrdStr excluded cls a b extra = strOrdCond excluded cls a b extra
modeOrdCond OrdPair excluded cls a b extra =
  let
    a0 = case extra of
      PairHead p -> p.a0
      _ -> PhpPropertyAccess a "value0"
    b0 = case extra of
      PairHead p -> p.b0
      _ -> PhpPropertyAccess b "value0"
    a1 = PhpPropertyAccess a "value1"
    b1 = PhpPropertyAccess b "value1"
  in
    if cls == ordLT then
      PhpBinOp "||" (PhpBinOp "<" a0 b0) (PhpBinOp "&&" (PhpBinOp "===" a0 b0) (PhpBinOp "<" a1 b1))
    else if cls == ordEQ then
      PhpBinOp "&&" (PhpBinOp "===" a0 b0) (PhpBinOp "===" a1 b1)
    else if Set.member ordLT excluded then
      PhpBinOp "||" (PhpBinOp "!==" a0 b0) (PhpBinOp "!==" a1 b1)
    else
      PhpBinOp "||" (PhpBinOp ">" a0 b0) (PhpBinOp "&&" (PhpBinOp "===" a0 b0) (PhpBinOp ">" a1 b1))

modeOrdCondNeg :: OrdMode -> String -> PhpExpr -> PhpExpr -> OrdExtra -> PhpExpr
modeOrdCondNeg OrdPrim cls a b _ = nativeOrdCondNeg cls a b
modeOrdCondNeg OrdStr cls a b extra = strOrdCondNeg cls a b extra
modeOrdCondNeg OrdPair cls a b extra =
  PhpUnaryOp "!" (modeOrdCond OrdPair Set.empty cls a b extra)

-- | Exact native PHP equivalents of `($x < $y ? LT : ($x === $y ? EQ : GT))`
-- | for total-order non-string primitives (`Int`, `Char`, `Boolean`).
nativeOrdCond :: Set String -> String -> PhpExpr -> PhpExpr -> PhpExpr
nativeOrdCond excluded cls a b
  | cls == ordLT = PhpBinOp "<" a b
  | cls == ordEQ = PhpBinOp "===" a b
  | Set.member ordLT excluded = PhpBinOp "!==" a b
  | otherwise = PhpBinOp ">" a b

nativeOrdCondNeg :: String -> PhpExpr -> PhpExpr -> PhpExpr
nativeOrdCondNeg cls a b
  | cls == ordGT = PhpBinOp "<=" a b
  | cls == ordLT = PhpBinOp ">=" a b
  | otherwise = PhpBinOp "!==" a b

-- | Lexicographical string comparison via `\strcmp`, reusing a pre-bound
-- | comparison integer when available.
strOrdCond :: Set String -> String -> PhpExpr -> PhpExpr -> OrdExtra -> PhpExpr
strOrdCond excluded cls a b = case _ of
  StrCmp cmp ->
    if cls == ordLT then PhpBinOp "<" cmp (PhpInt 0)
    else if cls == ordEQ then PhpBinOp "===" cmp (PhpInt 0)
    else if Set.member ordLT excluded then PhpBinOp "!==" cmp (PhpInt 0)
    else PhpBinOp ">" cmp (PhpInt 0)
  _ ->
    if cls == ordLT then PhpBinOp "<" (PhpNamedCall "\\strcmp" [ a, b ]) (PhpInt 0)
    else if cls == ordEQ then PhpBinOp "===" a b
    else if Set.member ordLT excluded then PhpBinOp "!==" a b
    else PhpBinOp ">" (PhpNamedCall "\\strcmp" [ a, b ]) (PhpInt 0)

strOrdCondNeg :: String -> PhpExpr -> PhpExpr -> OrdExtra -> PhpExpr
strOrdCondNeg cls a b = case _ of
  StrCmp cmp ->
    if cls == ordGT then PhpBinOp "<=" cmp (PhpInt 0)
    else if cls == ordLT then PhpBinOp ">=" cmp (PhpInt 0)
    else PhpBinOp "!==" cmp (PhpInt 0)
  _ ->
    if cls == ordGT then PhpBinOp "<=" (PhpNamedCall "\\strcmp" [ a, b ]) (PhpInt 0)
    else if cls == ordLT then PhpBinOp ">=" (PhpNamedCall "\\strcmp" [ a, b ]) (PhpInt 0)
    else PhpBinOp "!==" a b
