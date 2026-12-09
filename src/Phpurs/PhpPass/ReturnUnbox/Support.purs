-- | Shared types, constants, AST predicates, call matchers, and tracked-return
-- | variable discovery for `Phpurs.PhpPass.ReturnUnbox`.
module Phpurs.PhpPass.ReturnUnbox.Support
  ( CafInfo
  , FnInfo
  , ProductSig
  , RewriteResult
  , UnboxTarget
  , collectTopReturns
  , collectTrackedVars
  , containsTryCatch
  , isEligibleNew
  , isOutParamName
  , isPureCalleeExpr
  , isTrivialConst
  , matchLocalCall
  , matchTargetCall
  , mentionsOutParam
  , mentionsVarInExpr
  , outParamPrefix
  , parseValueFieldIndex
  , stripRef
  , unboxSuffix
  , varsInStmt
  , varsInStmts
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
import Phpurs.PhpAst.Traversal (children)
import Phpurs.Printer.Support (flattenCalls)

unboxSuffix :: String
unboxSuffix = "__phpurs_unboxed"

outParamPrefix :: String
outParamPrefix = "__phpurs_ro_"

type CafInfo =
  { cls :: String
  , args :: Array PhpExpr
  }

type FnInfo =
  { declId :: String
  , localName :: String
  , funcName :: String
  , args :: Array { name :: String, type_ :: String }
  , body :: Array PhpExpr
  , cafs :: Map String CafInfo
  }

type ProductSig =
  { cls :: String
  , numFields :: Int
  }

type UnboxTarget =
  { declId :: String
  , localName :: String
  , funcName :: String
  , unboxedPhpName :: String
  , arity :: Int
  , sig :: ProductSig
  }

type RewriteResult =
  { stmts :: Array PhpExpr
  , nextId :: Int
  , used :: Set String
  }

containsTryCatch :: Array PhpExpr -> Boolean
containsTryCatch = any go
  where
  go = case _ of
    PhpTryCatch _ _ _ -> true
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

isOutParamName :: String -> Boolean
isOutParamName s = String.take (String.length outParamPrefix) s == outParamPrefix

mentionsOutParam :: Array PhpExpr -> Boolean
mentionsOutParam = any go
  where
  go = case _ of
    PhpVar v -> isOutParamName v
    PhpAssign v rhs -> isOutParamName v || go rhs
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any go (children other)

isTrivialConst :: PhpExpr -> Boolean
isTrivialConst = case _ of
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpNew _ [] -> true
  PhpRaw s -> case String.stripSuffix (Pattern "::$instance") s of
    Just _ -> true
    Nothing -> false
  _ -> false

isEligibleNew :: String -> Array PhpExpr -> Boolean
isEligibleNew cls args = cls /= "" && A.length args >= 2 && A.length args <= 4

isPureCalleeExpr :: PhpExpr -> Boolean
isPureCalleeExpr = case _ of
  PhpVar _ -> true
  PhpGlobalVar _ _ -> true
  PhpCall (PhpGlobalVar (Just [ "Safe", "Coerce" ]) "coerce") [ PhpNull ] -> true
  _ -> false

matchTargetCall
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> PhpExpr
  -> Maybe { target :: UnboxTarget, callArgs :: Array PhpExpr }
matchTargetCall ns localToId targets expr = case matchLocalCall ns localToId expr of
  Just { targetId, args } -> case Map.lookup targetId targets of
    Just target | A.length args == target.arity -> Just { target, callArgs: args }
    _ -> Nothing
  Nothing -> Nothing

matchLocalCall
  :: Array String
  -> Map String String
  -> PhpExpr
  -> Maybe { targetId :: String, args :: Array PhpExpr }
matchLocalCall ns localToId expr =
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

parseValueFieldIndex :: String -> Int -> Maybe Int
parseValueFieldIndex prop numFields = case prop of
  "value0" | 0 < numFields -> Just 0
  "value1" | 1 < numFields -> Just 1
  "value2" | 2 < numFields -> Just 2
  "value3" | 3 < numFields -> Just 3
  _ -> Nothing

varsInStmts :: Array PhpExpr -> Set String
varsInStmts = foldl (\acc s -> Set.union acc (varsInStmt s)) Set.empty

varsInStmt :: PhpExpr -> Set String
varsInStmt = go
  where
  go = case _ of
    PhpVar v -> Set.singleton v
    PhpAssign v rhs -> Set.insert v (go rhs)
    PhpFunction caps _ _ _ -> Set.fromFoldable (map stripRef caps)
    PhpCompactFunction caps _ _ _ -> Set.fromFoldable (map stripRef caps)
    other -> foldl (\acc c -> Set.union acc (go c)) Set.empty (children other)

mentionsVarInExpr :: String -> PhpExpr -> Boolean
mentionsVarInExpr target = go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpAssign v rhs -> v == target || go rhs
    PhpRaw s -> String.contains (Pattern ("$" <> target)) s
    PhpFunction caps _ _ _ -> any (\c -> stripRef c == target) caps
    PhpCompactFunction caps _ _ _ -> any (\c -> stripRef c == target) caps
    other -> any go (children other)

stripRef :: String -> String
stripRef s = if String.take 1 s == "&" then String.drop 1 s else s

collectTopReturns :: Array PhpExpr -> Array PhpExpr
collectTopReturns = A.concatMap go
  where
  go = case _ of
    PhpReturn e -> [ e ]
    PhpIf _ t e -> collectTopReturns t <> collectTopReturns e
    PhpWhile _ b -> collectTopReturns b
    PhpSwitch _ cases def ->
      A.concatMap (\c -> collectTopReturns c.stmts) cases
        <> case def of
          Just d -> collectTopReturns d
          Nothing -> []
    _ -> []

-- | Discover the transitive closure of branch-temporary variables flowing into
-- | `return $v`, while checking that every `return` is either a tracked var,
-- | a `PhpNew`, a const CAF var, or a known product-returning peer call.
collectTrackedVars
  :: Set String
  -> FnInfo
  -> Array PhpExpr
  -> Maybe { tracked :: Set String, retExprs :: Array PhpExpr }
collectTrackedVars paramSet fn returns =
  let
    initStep acc e = case e of
      PhpVar v | not (Set.member v paramSet) && not (Map.member v fn.cafs) ->
        { tracked: Set.insert v acc.tracked, retExprs: acc.retExprs }
      _ ->
        { tracked: acc.tracked, retExprs: A.snoc acc.retExprs e }
    init = foldl initStep { tracked: Set.empty, retExprs: [] } returns
    expand tracked =
      let
        added = findCopiedSources paramSet fn.cafs tracked fn.body
        next = Set.union tracked added
      in
        if Set.size next == Set.size tracked then tracked else expand next
  in
    Just { tracked: expand init.tracked, retExprs: init.retExprs }

findCopiedSources
  :: Set String -> Map String CafInfo -> Set String -> Array PhpExpr -> Set String
findCopiedSources paramSet cafs tracked = foldl step Set.empty
  where
  step acc = case _ of
    PhpAssign lhs (PhpVar rhs)
      | Set.member lhs tracked
      , not (Set.member rhs paramSet)
      , not (Map.member rhs cafs) -> Set.insert rhs acc
    PhpIf _ t e -> Set.union acc
      ( Set.union (findCopiedSources paramSet cafs tracked t)
          (findCopiedSources paramSet cafs tracked e)
      )
    PhpWhile _ b -> Set.union acc (findCopiedSources paramSet cafs tracked b)
    PhpSwitch _ cases def ->
      let
        fromCases = foldl (\s c -> Set.union s (findCopiedSources paramSet cafs tracked c.stmts))
          acc
          cases
      in
        case def of
          Just d -> Set.union fromCases (findCopiedSources paramSet cafs tracked d)
          Nothing -> fromCases
    _ -> acc
