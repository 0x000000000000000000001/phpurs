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
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.String.CodeUnits as SCU
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.LetRecLift.Support
  ( flattenAbs
  , peel
  , peelOuterTyped
  , rewrapOuterTyped
  , sanitizeIdent
  )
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
    candidates = A.concatMap (collectGroupCandidates prefix mod.name mod.bindings) mod.bindings
  in
    if A.null candidates then mod
    else
      let
        replaceMap = Map.fromFoldable
          (map (\c -> Tuple (Tuple c.dictIdent c.fieldName) c.methodIdent) candidates)
        byDict = buildByDictMap candidates
        rewrittenGroups = A.concatMap
          (rewriteGroup mod.name replaceMap byDict)
          mod.bindings
      in
        mod { bindings = rewrittenGroups }

buildByDictMap :: Array LiftedMethod -> Map Ident (Array LiftedMethod)
buildByDictMap = foldl
  ( \acc c ->
      let
        prev = case Map.lookup c.dictIdent acc of
          Just xs -> xs
          Nothing -> []
      in
        Map.insert c.dictIdent (A.snoc prev c) acc
  )
  Map.empty

collectGroupCandidates
  :: String
  -> ModuleName
  -> Array (BackendBindingGroup Ident NeutralExpr)
  -> BackendBindingGroup Ident NeutralExpr
  -> Array LiftedMethod
collectGroupCandidates prefix modName allGroups group =
  A.concatMap (collectBindingCandidates prefix modName allGroups) group.bindings

collectBindingCandidates
  :: String
  -> ModuleName
  -> Array (BackendBindingGroup Ident NeutralExpr)
  -> Tuple Ident NeutralExpr
  -> Array LiftedMethod
collectBindingCandidates prefix modName allGroups (Tuple dictIdent expr) =
  case peel expr of
    Lit (LitRecord props) ->
      A.mapMaybe (checkProp prefix modName allGroups dictIdent) props
    _ -> []

checkProp
  :: String
  -> ModuleName
  -> Array (BackendBindingGroup Ident NeutralExpr)
  -> Ident
  -> Prop NeutralExpr
  -> Maybe LiftedMethod
checkProp prefix modName allGroups dictIdent (Prop fieldName fieldVal) =
  if isUpperStart fieldName then Nothing
  else case flattenAbs fieldVal of
    Just { params } | not (A.null params) ->
      if anyGroupAccesses modName dictIdent fieldName allGroups then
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
      else Nothing
    _ -> Nothing

isUpperStart :: String -> Boolean
isUpperStart s = case SCU.charAt 0 s of
  Just c -> c >= 'A' && c <= 'Z'
  Nothing -> false

anyGroupAccesses
  :: ModuleName
  -> Ident
  -> String
  -> Array (BackendBindingGroup Ident NeutralExpr)
  -> Boolean
anyGroupAccesses modName dictIdent fieldName =
  any (\g -> any (\(Tuple _ e) -> exprAccesses modName dictIdent fieldName e) g.bindings)

exprAccesses :: ModuleName -> Ident -> String -> NeutralExpr -> Boolean
exprAccesses modName dictIdent fieldName (NeutralExpr syntax) = case syntax of
  Accessor target (GetProp prop)
    | prop == fieldName
    , Var (Qualified (Just m) id) <- peel target
    , m == modName && id == dictIdent -> true
  other -> any (exprAccesses modName dictIdent fieldName) other

rewriteGroup
  :: ModuleName
  -> Map DictFieldKey Ident
  -> Map Ident (Array LiftedMethod)
  -> BackendBindingGroup Ident NeutralExpr
  -> Array (BackendBindingGroup Ident NeutralExpr)
rewriteGroup modName replaceMap byDict group =
  let
    liftedHere = A.concatMap
      ( \(Tuple ident _) -> case Map.lookup ident byDict of
          Just ms -> ms
          Nothing -> []
      )
      group.bindings
    methodGroups =
      if A.null liftedHere then []
      else
        let
          rewrittenMethods = map
            (\m -> Tuple m.methodIdent (replaceAccesses modName replaceMap m.methodExpr))
            liftedHere
          methodGroupRec =
            if A.length rewrittenMethods == 1 then
              case A.index rewrittenMethods 0 of
                Just (Tuple mid me) -> exprMentionsVar modName mid me
                Nothing -> false
            else true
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
