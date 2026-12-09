-- | Shared types, constants, AST predicates, mention counters, and runtime
-- | comparator guard helpers for `Phpurs.PhpPass.OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Support
  ( FnInfo
  , LeadingSpec
  , OrdMode(..)
  , SpecTarget
  , allOrdTags
  , cloneSuffix
  , containsLoop
  , countAssignsInStmts
  , countMentionsInStmts
  , countValidOrdTestsInStmts
  , dropAt
  , endsWithExit
  , isAssignedInStmts
  , isCapturedInStmts
  , isOrdClass
  , isPureRepeatable
  , matchCall2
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
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
import Phpurs.Printer.Support (flattenCalls)

ordLT :: String
ordLT = "\\Data\\Ordering\\Data_Ordering_LT"

ordEQ :: String
ordEQ = "\\Data\\Ordering\\Data_Ordering_EQ"

ordGT :: String
ordGT = "\\Data\\Ordering\\Data_Ordering_GT"

allOrdTags :: Set String
allOrdTags = Set.fromFoldable [ ordLT, ordEQ, ordGT ]

cloneSuffix :: String
cloneSuffix = "__phpurs_ord_native"

pairCloneSuffix :: String
pairCloneSuffix = "__phpurs_ord_pair"

pairCmpSlot :: String
pairCmpSlot = "__phpurs_ord_pair_prim_cmp"

data OrdMode
  = OrdPrim
  | OrdPair

modeSuffix :: OrdMode -> String
modeSuffix OrdPrim = cloneSuffix
modeSuffix OrdPair = pairCloneSuffix

type FnInfo =
  { declId :: String
  , localName :: String
  , funcName :: String
  , args :: Array { name :: String, type_ :: String }
  , retType :: String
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
  , retType :: String
  }

pairCmpCheck :: String -> PhpExpr
pairCmpCheck cVar =
  PhpBinOp "===" (PhpVar cVar) (PhpRaw ("($GLOBALS['" <> pairCmpSlot <> "'] ?? false)"))

nativeCmpCheck :: String -> PhpExpr
nativeCmpCheck cVar = nativeCmpCheckExpr (PhpVar cVar)

nativeCmpCheckExpr :: PhpExpr -> PhpExpr
nativeCmpCheckExpr cmpExpr =
  let
    eqSlot key = PhpBinOp "===" cmpExpr (PhpRaw ("($GLOBALS['" <> key <> "'] ?? false)"))
  in
    PhpBinOp "||"
      (PhpBinOp "||" (eqSlot "__phpurs_ord_int_cmp") (eqSlot "__phpurs_ord_str_cmp"))
      (PhpBinOp "||" (eqSlot "__phpurs_ord_char_cmp") (eqSlot "__phpurs_ord_bool_cmp"))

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

isOrdClass :: String -> Boolean
isOrdClass cls = cls == ordLT || cls == ordEQ || cls == ordGT

endsWithExit :: Array PhpExpr -> Boolean
endsWithExit stmts = case A.last stmts of
  Just (PhpReturn _) -> true
  Just (PhpGoto _) -> true
  Just (PhpThrow _) -> true
  _ -> false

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

containsLoop :: Array PhpExpr -> Boolean
containsLoop = any go
  where
  go = case _ of
    PhpLabel _ -> true
    PhpWhile _ _ -> true
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

isAssignedInStmts :: String -> Array PhpExpr -> Boolean
isAssignedInStmts target = any go
  where
  go = case _ of
    PhpAssign v rhs -> v == target || go rhs
    other -> any go (children other)

countAssignsInStmts :: String -> Array PhpExpr -> Int
countAssignsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpAssign v rhs -> (if v == target then 1 else 0) + go rhs
    other -> foldl (\acc c -> acc + go c) 0 (children other)

isCapturedInStmts :: String -> Array PhpExpr -> Boolean
isCapturedInStmts target = any go
  where
  go = case _ of
    PhpFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    PhpCompactFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    other -> any go (children other)

mentionsVarInStmts :: String -> Array PhpExpr -> Boolean
mentionsVarInStmts target = any (mentionsVarInExpr target)

mentionsVarInExpr :: String -> PhpExpr -> Boolean
mentionsVarInExpr target = go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    PhpCompactFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    other -> any go (children other)

countMentionsInStmts :: String -> Array PhpExpr -> Int
countMentionsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpVar v -> if v == target then 1 else 0
    PhpFunction caps _ _ body ->
      (if any (\c -> c == target || c == ("&" <> target)) caps then 1 else 0)
        + foldl (\acc c -> acc + go c) 0 body
    PhpCompactFunction caps _ _ body ->
      (if any (\c -> c == target || c == ("&" <> target)) caps then 1 else 0)
        + foldl (\acc c -> acc + go c) 0 body
    other -> foldl (\acc c -> acc + go c) 0 (children other)

countValidOrdTestsInStmts :: String -> Array PhpExpr -> Int
countValidOrdTestsInStmts target = foldl (\acc s -> acc + go s) 0
  where
  go = case _ of
    PhpInstanceOf (PhpVar v) cls | v == target && isOrdClass cls -> 1
    PhpUnaryOp "!" (PhpInstanceOf (PhpVar v) cls) | v == target && isOrdClass cls -> 1
    PhpFunction _ _ _ _ -> 0
    PhpCompactFunction _ _ _ _ -> 0
    other -> foldl (\acc c -> acc + go c) 0 (children other)

dropAt :: forall a. Int -> Array a -> Array a
dropAt idx arr = A.take idx arr <> A.drop (idx + 1) arr
