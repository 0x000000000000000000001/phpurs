-- | Top-level dictionary record method lifting on `NeutralExpr`.
-- |
-- | For top-level record bindings whose fields hold lambdas (e.g. derived or
-- | recursive `Eq` / `Ord` typeclass dictionaries like `eqRegex = { eq: \x y -> ... }`),
-- | lifts each intra-module-referenced method lambda into a module-level function
-- | and rewrites intra-module `dict.method` accesses to direct function references.
-- | Eliminates `$GLOBALS[dict]->method` property lookups + double-closure calls
-- | and unlocks self-TCO on recursive dictionary methods while keeping `dict` intact
-- | for external and polymorphic callers.
module Phpurs.TastPass.LetRecLift.DictLift
  ( liftDictMethods
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.Names (isUpperStart)
import Phpurs.TastPass.Common.NeutralExpr (peel, peelOuterTyped, rewrapOuterTyped)
import Phpurs.TastPass.LetRecLift.Support (flattenAbs, sanitizeIdent)
import PureScript.Backend.Optimizer.Convert (BackendBindingGroup, BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

type DictFieldKey = Tuple Ident String

type LiftedMethod =
  { dictIdent :: Ident
  , fieldName :: String
  , methodIdent :: Ident
  , methodExpr :: NeutralExpr
  }

liftDictMethods :: String -> BackendModule -> BackendModule
liftDictMethods prefix mod =
  let
    accessed = collectAccessedProps mod.name mod.bindings
    candidates = A.concatMap (collectGroupCandidates prefix accessed) mod.bindings
  in
    if A.null candidates then mod
    else
      let
        replaceMap = Map.fromFoldable
          (map (\c -> Tuple (Tuple c.dictIdent c.fieldName) c.methodIdent) candidates)
        byDict = buildByDictMap candidates
        rewrittenGroups = A.concatMap (rewriteGroup mod.name replaceMap byDict) mod.bindings
      in
        mod { bindings = rewrittenGroups }

-- | Single upfront O(AST) pass collecting every intra-module `dict.prop` access
-- | so candidate method checks are O(log K) instead of rescanning the module.
collectAccessedProps
  :: ModuleName -> Array (BackendBindingGroup Ident NeutralExpr) -> Set DictFieldKey
collectAccessedProps modName =
  foldl (\acc g -> foldl (\a (Tuple _ e) -> go e a) acc g.bindings) Set.empty
  where
  go (NeutralExpr syntax) acc = case syntax of
    Accessor target (GetProp prop) ->
      let
        acc' = case peel target of
          Var (Qualified (Just m) id) | m == modName -> Set.insert (Tuple id prop) acc
          _ -> acc
      in
        go target acc'
    other -> foldl (\a child -> go child a) acc other

buildByDictMap :: Array LiftedMethod -> Map Ident (Array LiftedMethod)
buildByDictMap = foldl
  ( \acc c ->
      let
        prev = fromMaybe [] (Map.lookup c.dictIdent acc)
      in
        Map.insert c.dictIdent (A.snoc prev c) acc
  )
  Map.empty

collectGroupCandidates
  :: String -> Set DictFieldKey -> BackendBindingGroup Ident NeutralExpr -> Array LiftedMethod
collectGroupCandidates prefix accessed group =
  A.concatMap (collectBindingCandidates prefix accessed) group.bindings

collectBindingCandidates
  :: String -> Set DictFieldKey -> Tuple Ident NeutralExpr -> Array LiftedMethod
collectBindingCandidates prefix accessed (Tuple dictIdent expr) = case peel expr of
  Lit (LitRecord props) -> A.mapMaybe (checkProp prefix accessed dictIdent) props
  _ -> []

checkProp :: String -> Set DictFieldKey -> Ident -> Prop NeutralExpr -> Maybe LiftedMethod
checkProp prefix accessed dictIdent (Prop fieldName fieldVal) =
  -- Skip uppercase-initial fields (typeclass superclass dictionary projections
  -- like `Eq0` or `Semigroup0`, which are thunks/records rather than methods).
  if isUpperStart fieldName then Nothing
  else case flattenAbs fieldVal of
    Just { params }
      | not (A.null params) && Set.member (Tuple dictIdent fieldName) accessed ->
          let
            methodName = prefix <> "dict_" <> sanitizeIdent (unwrap dictIdent) <> "_"
              <> sanitizeIdent fieldName
          in
            Just
              { dictIdent
              , fieldName
              , methodIdent: Ident methodName
              , methodExpr: fieldVal
              }
    _ -> Nothing

rewriteGroup
  :: ModuleName
  -> Map DictFieldKey Ident
  -> Map Ident (Array LiftedMethod)
  -> BackendBindingGroup Ident NeutralExpr
  -> Array (BackendBindingGroup Ident NeutralExpr)
rewriteGroup modName replaceMap byDict group =
  let
    liftedHere = A.concatMap (\(Tuple ident _) -> fromMaybe [] (Map.lookup ident byDict))
      group.bindings
    methodGroups =
      if A.null liftedHere then []
      else
        let
          rewrittenMethods = map
            (\m -> Tuple m.methodIdent (replaceAccesses modName replaceMap m.methodExpr))
            liftedHere
          methodGroupRec = case rewrittenMethods of
            [ Tuple mid me ] -> exprMentionsVar modName mid me
            _ -> true
        in
          [ { recursive: methodGroupRec, bindings: rewrittenMethods } ]
    rewrittenBindings = map
      ( \(Tuple ident expr) ->
          case Map.lookup ident byDict of
            Just ms ->
              let
                fieldMap = Map.fromFoldable (map (\m -> Tuple m.fieldName m.methodIdent) ms)
              in
                Tuple ident (rewriteDictRecord modName replaceMap fieldMap expr)
            Nothing ->
              Tuple ident (replaceAccesses modName replaceMap expr)
      )
      group.bindings
  in
    methodGroups <> [ group { bindings = rewrittenBindings } ]

rewriteDictRecord
  :: ModuleName
  -> Map DictFieldKey Ident
  -> Map String Ident
  -> NeutralExpr
  -> NeutralExpr
rewriteDictRecord modName replaceMap fieldMap expr =
  let
    Tuple outerTys core = peelOuterTyped expr
  in
    case peel core of
      Lit (LitRecord props) ->
        let
          props' = map
            ( \(Prop k v) -> case Map.lookup k fieldMap of
                Just mid -> Prop k (NeutralExpr (Var (Qualified (Just modName) mid)))
                Nothing -> Prop k (replaceAccesses modName replaceMap v)
            )
            props
        in
          rewrapOuterTyped outerTys (NeutralExpr (Lit (LitRecord props')))
      _ -> replaceAccesses modName replaceMap expr

replaceAccesses :: ModuleName -> Map DictFieldKey Ident -> NeutralExpr -> NeutralExpr
replaceAccesses modName replaceMap (NeutralExpr syntax) = case syntax of
  Accessor target (GetProp prop)
    | Var (Qualified (Just m) id) <- peel target
    , m == modName
    , Just mid <- Map.lookup (Tuple id prop) replaceMap ->
        NeutralExpr (Var (Qualified (Just modName) mid))
  other -> NeutralExpr (map (replaceAccesses modName replaceMap) other)

exprMentionsVar :: ModuleName -> Ident -> NeutralExpr -> Boolean
exprMentionsVar modName targetIdent (NeutralExpr syntax) = case syntax of
  Var (Qualified (Just m) id) | m == modName && id == targetIdent -> true
  other -> any (exprMentionsVar modName targetIdent) other
