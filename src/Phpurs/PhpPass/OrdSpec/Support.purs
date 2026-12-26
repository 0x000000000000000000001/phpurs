-- | Shared types, constants, AST predicates, mention counters, and runtime
-- | comparator guard helpers for `Phpurs.PhpPass.OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Support
  ( FnInfo
  , LeadingSpec
  , OrdExtra(..)
  , OrdMode(..)
  , SpecTarget
  , allOrdTags
  , cloneSuffix
  , containsLoopOrBranchLabel
  , countAssignsInStmts
  , countMentionsInStmts
  , countValidOrdTestsInStmts
  , dropAt
  , isAssignedInStmts
  , isCapturedInStmts
  , isOrdClass
  , isPureRepeatable
  , matchCall2
  , matchCompareProp
  , matchPeerCall
  , mentionsVarInExpr
  , mentionsVarInStmts
  , modeSuffix
  , nativeCmpCheck
  , nativeCmpCheckExpr
  , ordEQ
  , ordGT
  , ordLT
  , pairCloneSuffix
  , pairCmpCheck
  , pairCmpSlot
  , strCloneSuffix
  , strCmpCheck
  , strCmpCheckExpr
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (flattenCalls, isAssignedIn, mentionsVar, stripRef)
import Phpurs.PhpAst.Traversal (localChildren)
import Phpurs.RuntimeNames as RuntimeNames

ordLT :: String
ordLT = "\\Data\\Ordering\\" <> RuntimeNames.orderingLtClass

ordEQ :: String
ordEQ = "\\Data\\Ordering\\" <> RuntimeNames.orderingEqClass

ordGT :: String
ordGT = "\\Data\\Ordering\\" <> RuntimeNames.orderingGtClass

allOrdTags :: Set String
allOrdTags = Set.fromFoldable [ ordLT, ordEQ, ordGT ]

cloneSuffix :: String
cloneSuffix = "__phpurs_ord_native"

strCloneSuffix :: String
strCloneSuffix = "__phpurs_ord_str"

pairCloneSuffix :: String
pairCloneSuffix = "__phpurs_ord_pair"

pairCmpSlot :: String
pairCmpSlot = "__phpurs_ord_pair_prim_cmp"

data OrdMode
  = OrdPrim
  | OrdStr
  | OrdPair

data OrdExtra
  = NoExtra
  | StrCmp PhpExpr
  | PairHead { a0 :: PhpExpr, b0 :: PhpExpr }

modeSuffix :: OrdMode -> String
modeSuffix OrdPrim = cloneSuffix
modeSuffix OrdStr = strCloneSuffix
modeSuffix OrdPair = pairCloneSuffix

type FnInfo =
  { declId :: String
  , localName :: String
  , funcName :: String
  , args :: Array { name :: String, type_ :: String }
  , body :: Array PhpExpr
  }

type SpecTarget =
  { paramIdx :: Int
  , localName :: String
  , arity :: Int
  }

type LeadingSpec =
  { cVar :: String
  , usedArgs :: Array { name :: String, type_ :: String }
  , initStmt :: PhpExpr
  , restStmts :: Array PhpExpr
  , funcName :: String
  , localName :: String
  }

pairCmpCheck :: String -> PhpExpr
pairCmpCheck cVar =
  PhpBinOp "===" (PhpVar cVar) (PhpBinOp "??" (PhpGlobalSlot pairCmpSlot) (PhpBoolean false))

strCmpCheck :: String -> PhpExpr
strCmpCheck cVar = strCmpCheckExpr (PhpVar cVar)

strCmpCheckExpr :: PhpExpr -> PhpExpr
strCmpCheckExpr cmpExpr =
  PhpBinOp "===" cmpExpr
    (PhpBinOp "??" (PhpGlobalSlot "__phpurs_ord_str_cmp") (PhpBoolean false))

nativeCmpCheck :: String -> PhpExpr
nativeCmpCheck cVar = nativeCmpCheckExpr (PhpVar cVar)

-- | Guard for non-string primitive comparators where PHP `<`/`===`/`>` is exact
-- | (`Int`, `Char`, `Boolean`). `String` uses `strCmpCheckExpr` with `\strcmp`
-- | to avoid PHP numeric-string coercion.
nativeCmpCheckExpr :: PhpExpr -> PhpExpr
nativeCmpCheckExpr cmpExpr =
  let
    eqSlot key =
      PhpBinOp "===" cmpExpr (PhpBinOp "??" (PhpGlobalSlot key) (PhpBoolean false))
  in
    PhpBinOp "||"
      (PhpBinOp "||" (eqSlot "__phpurs_ord_int_cmp") (eqSlot "__phpurs_ord_char_cmp"))
      (eqSlot "__phpurs_ord_bool_cmp")

matchPeerCall
  :: Array String
  -> Map String String
  -> PhpExpr
  -> Maybe { targetId :: String, args :: Array PhpExpr }
matchPeerCall ns localToId expr =
  let
    Tuple fn args = flattenCalls expr
  in
    if A.null args then Nothing
    else case fn of
      PhpGlobalVar (Just callNs) localName | callNs == ns ->
        map (\targetId -> { targetId, args }) (Map.lookup localName localToId)
      PhpGlobalVar Nothing localName ->
        map (\targetId -> { targetId, args }) (Map.lookup localName localToId)
      _ -> Nothing

matchCall2 :: String -> PhpExpr -> Maybe { a :: PhpExpr, b :: PhpExpr }
matchCall2 cVar = case _ of
  PhpCall (PhpVar v) [ a, b ] | v == cVar -> Just { a, b }
  PhpCall (PhpCall (PhpVar v) [ a ]) [ b ] | v == cVar -> Just { a, b }
  _ -> Nothing

matchCompareProp :: PhpExpr -> Maybe String
matchCompareProp = case _ of
  PhpRecordAccess (PhpVar v) "compare" -> Just v
  PhpPropertyAccess (PhpVar v) "compare" -> Just v
  _ -> Nothing

isOrdClass :: String -> Boolean
isOrdClass cls = cls == ordLT || cls == ordEQ || cls == ordGT

isPureRepeatable :: PhpExpr -> Boolean
isPureRepeatable = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpPropertyAccess e _ -> isPureRepeatable e
  PhpRecordAccess e _ -> isPureRepeatable e
  _ -> false

-- | True when a function body contains a loop (`while` or TCO label) or a
-- | pre-`BranchClean` multi-way branch label (`end_branch_*`). Matching all
-- | local labels preserves specialization of non-recursive 3-way `Ordering`
-- | dispatch helpers (tested by `tests/codegen/direct/ord-spec.mjs`).
containsLoopOrBranchLabel :: Array PhpExpr -> Boolean
containsLoopOrBranchLabel = any go
  where
  go = case _ of
    PhpLabel _ -> true
    PhpWhile _ _ -> true
    other -> any go (localChildren other)

isAssignedInStmts :: String -> Array PhpExpr -> Boolean
isAssignedInStmts target = any (isAssignedIn target)

countAssignsInStmts :: String -> Array PhpExpr -> Int
countAssignsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  byRefTarget = "&" <> target
  go = case _ of
    PhpAssign v rhs -> (if v == target then 1 else 0) + go rhs
    PhpAssignExpr (PhpVar v) rhs -> (if v == target then 1 else 0) + go rhs
    PhpUnset v -> if v == target then 1 else 0
    PhpFunction caps _ _ _ -> if A.elem byRefTarget caps then 1 else 0
    PhpCompactFunction caps _ _ _ -> if A.elem byRefTarget caps then 1 else 0
    PhpTryCatch tryB errVar catchB ->
      (if errVar == target then 1 else 0)
        + foldl (\acc c -> acc + go c) 0 tryB
        + foldl (\acc c -> acc + go c) 0 catchB
    other -> foldl (\acc c -> acc + go c) 0 (localChildren other)

isCapturedInStmts :: String -> Array PhpExpr -> Boolean
isCapturedInStmts target = any go
  where
  go = case _ of
    PhpFunction caps _ _ _ -> any (\c -> stripRef c == target) caps
    PhpCompactFunction caps _ _ _ -> any (\c -> stripRef c == target) caps
    other -> any go (localChildren other)

mentionsVarInStmts :: String -> Array PhpExpr -> Boolean
mentionsVarInStmts target = any (mentionsVar target)

mentionsVarInExpr :: String -> PhpExpr -> Boolean
mentionsVarInExpr = mentionsVar

countMentionsInStmts :: String -> Array PhpExpr -> Int
countMentionsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  rawPat = Pattern ("$" <> target)
  go = case _ of
    PhpVar v -> if v == target then 1 else 0
    PhpUnset v -> if v == target then 1 else 0
    PhpRaw s -> if String.contains rawPat s then 1 else 0
    PhpFunction caps _ _ _ -> if any (\c -> stripRef c == target) caps then 1 else 0
    PhpCompactFunction caps _ _ _ -> if any (\c -> stripRef c == target) caps then 1 else 0
    other -> foldl (\acc c -> acc + go c) 0 (localChildren other)

countValidOrdTestsInStmts :: String -> Array PhpExpr -> Int
countValidOrdTestsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpInstanceOf (PhpVar v) cls | v == target && isOrdClass cls -> 1
    PhpUnaryOp "!" (PhpInstanceOf (PhpVar v) cls) | v == target && isOrdClass cls -> 1
    other -> foldl (\acc c -> acc + go c) 0 (localChildren other)

dropAt :: forall a. Int -> Array a -> Array a
dropAt idx arr = A.take idx arr <> A.drop (idx + 1) arr
