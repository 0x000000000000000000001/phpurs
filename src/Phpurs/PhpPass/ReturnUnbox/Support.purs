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
  , isEligibleNew
  , isOutParamName
  , isPureCalleeExpr
  , isTrivialConst
  , matchLocalCall
  , matchTargetCall
  , mentionsOutParam
  , outParamPrefix
  , parseValueFieldIndex
  , unboxSuffix
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (flattenCalls)
import Phpurs.PhpAst.Traversal (localChildren)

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

isOutParamName :: String -> Boolean
isOutParamName s = isJust (String.stripPrefix (Pattern outParamPrefix) s)

mentionsOutParam :: Array PhpExpr -> Boolean
mentionsOutParam = any go
  where
  go = case _ of
    PhpVar v -> isOutParamName v
    PhpAssign v rhs -> isOutParamName v || go rhs
    other -> any go (localChildren other)

isTrivialConst :: PhpExpr -> Boolean
isTrivialConst = case _ of
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpNew _ [] -> true
  PhpRaw s -> isJust (String.stripSuffix (Pattern "::$instance") s)
  _ -> false

isEligibleNew :: String -> Array PhpExpr -> Boolean
isEligibleNew cls args =
  cls /= ""
    && A.length args >= Budget.returnUnboxMinFields
    && A.length args <= Budget.returnUnboxMaxFields

isPureCalleeExpr :: PhpExpr -> Boolean
isPureCalleeExpr = case _ of
  PhpVar _ -> true
  PhpGlobalVar _ _ -> true
  -- `Safe.Coerce.coerce(null)` is an erased newtype-identity dictionary lookup
  -- with zero side effects, safe to evaluate after an unboxed product call.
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
-- | `return $v`, splitting direct non-tracked return expressions from tracked slots.
collectTrackedVars
  :: Set String
  -> FnInfo
  -> Array PhpExpr
  -> { tracked :: Set String, retExprs :: Array PhpExpr }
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
    { tracked: expand init.tracked, retExprs: init.retExprs }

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
