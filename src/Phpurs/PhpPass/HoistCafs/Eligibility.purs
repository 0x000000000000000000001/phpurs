-- | Purity, closedness, and loop-presence predicates deciding which
-- | subexpressions `HoistCafs` may float into lazy CAF or LICM slots.
module Phpurs.PhpPass.HoistCafs.Eligibility
  ( hasLoop
  , isHoistable
  , isNonNullResult
  , isPureClosed
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Maybe (Maybe(..))
import Data.String as String
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)

hasLoop :: Array PhpExpr -> Boolean
hasLoop = any checkExpr
  where
  checkExpr = case _ of
    PhpGoto lbl -> String.take 9 lbl == "tco_loop_"
    PhpWhile _ _ -> true
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any checkExpr (children other)

isNonNullResult :: PhpExpr -> Boolean
isNonNullResult = case _ of
  PhpFunction _ _ _ _ -> true
  PhpNew _ _ -> true
  PhpAssocArray _ -> true
  _ -> false

-- | Eligibility predicate for hoisting a closed pure expression.
-- | Requires at least one allocating/computing form (`PhpCall`, non-nullary `PhpNew`,
-- | or `PhpAssocArray`) and a minimum size so trivial reads are untouched.
isHoistable :: Boolean -> PhpExpr -> Boolean
isHoistable isLoop expr = case expr of
  PhpFunction caps args _ _ ->
    A.null caps && A.length args > 0
  _ ->
    hasWorthwhileWork expr
      && exprNodes expr >= 4
      && isPureClosed isLoop expr

hasWorthwhileWork :: PhpExpr -> Boolean
hasWorthwhileWork = case _ of
  PhpCall _ _ -> true
  PhpNew _ args -> not (A.null args)
  PhpAssocArray _ -> true
  other -> any hasWorthwhileWork (children other)

exprNodes :: PhpExpr -> Int
exprNodes e = 1 + foldl (\acc c -> acc + exprNodes c) 0 (children e)

isPureClosed :: Boolean -> PhpExpr -> Boolean
isPureClosed isLoop = go
  where
  go = case _ of
    PhpFunction caps args _ _ -> A.null caps && A.length args > 0
    PhpGlobalVar mbMod ident -> isPureModuleRef mbMod ident
    PhpCall fn args -> calleeAllowed isLoop fn && go fn && all go args
    PhpNew _ args -> all go args
    PhpArray xs -> all go xs
    PhpAssocArray [] -> false
    PhpAssocArray [ { key: "value" } ] -> false
    PhpAssocArray xs -> all (\p -> go p.value) xs
    PhpPropertyAccess e _ -> go e
    PhpRecordAccess e _ -> go e
    PhpArrayIndex a i -> go a && go i
    PhpBinOp _ a b -> go a && go b
    PhpUnaryOp _ e -> go e
    PhpInstanceOf e _ -> go e
    PhpClone e -> go e
    PhpTernary c t e -> go c && go t && go e
    PhpMatch s cs d -> go s && all (\c -> go c.val && go c.body) cs && go d
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    PhpNull -> true
    _ -> false

-- | For cross-call static CAF hoisting (non-loop), restrict calls to pure stdlib
-- | dictionary/combinator modules (`Data.*`, `Control.*`, `Foreign.Object`, `Record.*`).
-- | Inside a TCO loop (per-call LICM, zero cross-call state), any pure module is allowed.
calleeAllowed :: Boolean -> PhpExpr -> Boolean
calleeAllowed isLoop fn =
  if isLoop then true
  else case fn of
    PhpGlobalVar (Just parts) _ -> isStdPureLib parts
    PhpCall inner _ -> calleeAllowed isLoop inner
    PhpRecordAccess _ _ -> true
    PhpPropertyAccess _ _ -> true
    _ -> false

isStdPureLib :: Array String -> Boolean
isStdPureLib parts = case A.head parts of
  Just "Data" -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
  Just "Control" -> not (A.elem "ST" parts)
  Just "Record" -> not (A.elem "ST" parts)
  Just "Foreign" -> parts == [ "Foreign", "Object" ]
  _ -> false

isPureModuleRef :: Maybe (Array String) -> String -> Boolean
isPureModuleRef mbMod ident = case mbMod of
  Nothing -> true
  Just parts -> case A.head parts of
    Just "Effect" ->
      (parts == [ "Effect" ] || parts == [ "Effect", "Class" ]) && isPureDictIdent ident
    Just "Bench" -> false
    Just "Debug" -> false
    Just "Partial" -> false
    Just "Node" -> false
    Just "Random" -> false
    Just "Unsafe" -> false
    Just "Test" -> not (A.elem "QuickCheck" parts)
    Just _ -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
    Nothing -> true

isPureDictIdent :: String -> Boolean
isPureDictIdent name =
  String.take 5 name == "monad"
    || String.take 7 name == "functor"
    || String.take 5 name == "apply"
    || String.take 11 name == "applicative"
    || String.take 4 name == "bind"
