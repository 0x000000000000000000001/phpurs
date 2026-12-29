-- | Whole-program Release declaration reachability and export-demand pruning
-- | for `phpurs`, powered by the target-independent `Purlog.Demand` solver.
-- |
-- | Runs only in `--release` with an explicit `--main <Module>` (never in `--dev`).
module Phpurs.Analysis.PurlogDemand
  ( module ReExport
  , applyDemandToCaptures
  , computePhpDemand
  , demandHashForModule
  , formatDemandStats
  , isModuleReachable
  , pruneModuleWithDemand
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Phpurs.Analysis.PurlogDemand.Facts (extractModuleFacts) as ReExport
import Phpurs.Analysis.PurlogDemand.Facts
  ( conditionalStdlibHelpers
  , extractModuleFacts
  , intrinsicWholeOnReachMods
  , scanPhpFfiTargetMods
  )
import Phpurs.Hash (fingerprintBytes, fingerprintString)
import PureScript.Backend.Optimizer.CoreFn
  ( Ann
  , Bind(..)
  , Binding(..)
  , Expr(..)
  , Ident(..)
  , Module(..)
  , ModuleName(..)
  , ReExport(..)
  , importName
  )
import Purlog.Demand
  ( DeclRef
  , DemandResult
  , ModuleFacts
  , defaultPolicy
  , emptyDemand
  , solveDemand
  )

computePhpDemand
  :: Maybe String
  -> Array (Module Ann)
  -> Map String ModuleFacts
  -> Map ModuleName String
  -> DemandResult
computePhpDemand mbMain mods precomputedFacts foreignSources = case mbMain of
  Nothing -> emptyDemand
  Just mainMod ->
    let
      facts = map
        ( \mod@(Module m) ->
            fromMaybe (extractModuleFacts mod) (Map.lookup (unwrap m.name) precomputedFacts)
        )
        mods
      knownMods = Set.fromFoldable (map _.name facts)
      modByKey = Map.fromFoldable
        (map (\f -> Tuple (String.replaceAll (Pattern ".") (Replacement "_") f.name) f.name) facts)
      ffiPairs = Map.toUnfoldable foreignSources :: Array (Tuple ModuleName String)
      ffiWholeMods = foldl
        (\acc (Tuple (ModuleName nm) src) -> if String.null src then acc else Set.insert nm acc)
        Set.empty
        ffiPairs
      ffiTargets = Array.concatMap
        ( \(Tuple (ModuleName nm) src) ->
            if String.null src then []
            else map (\toMod -> { fromMod: nm, toMod })
              (scanPhpFfiTargetMods knownMods modByKey src)
        )
        ffiPairs
      policy = (defaultPolicy mainMod)
        { wholeOnReachMods = Set.union intrinsicWholeOnReachMods ffiWholeMods
        , modWholeTargets = ffiTargets
        , modHelperRefs = buildConditionalHelpers facts <> buildSpecDiscoveryHelpers knownMods facts
        }
    in
      solveDemand policy facts

buildConditionalHelpers :: Array ModuleFacts -> Array { fromMod :: String, target :: DeclRef }
buildConditionalHelpers = Array.concatMap \f ->
  case Map.lookup f.name conditionalStdlibHelpers of
    Nothing -> []
    Just hs -> Array.mapMaybe
      ( \h ->
          if Map.member h f.declRefs || Array.elem h f.foreignNames then
            Just { fromMod: f.name, target: { mod: f.name, ident: h } }
          else Nothing
      )
      hs

buildSpecDiscoveryHelpers
  :: Set String -> Array ModuleFacts -> Array { fromMod :: String, target :: DeclRef }
buildSpecDiscoveryHelpers knownMods facts =
  if not (Set.member "Test.Spec.Discovery" knownMods) then []
  else Array.mapMaybe
    ( \f ->
        if f.name /= "Test.Spec.Discovery" && Array.elem "spec" f.exports then
          Just { fromMod: "Test.Spec.Discovery", target: { mod: f.name, ident: "spec" } }
        else Nothing
    )
    facts

demandHashForModule :: DemandResult -> String -> String
demandHashForModule demand modName =
  if not demand.enabled then "ALL"
  else if Set.member modName demand.wholeReachableMods then "WHOLE"
  else
    let
      live = Array.sort
        (Array.fromFoldable (fromMaybe Set.empty (Map.lookup modName demand.reachableDeclsByMod)))
      ext = Array.sort
        (Array.fromFoldable (fromMaybe Set.empty (Map.lookup modName demand.extDemandedByMod)))
    in
      if Array.null live && Array.null ext then "EMPTY"
      else fingerprintString
        ( fingerprintBytes
            (Bytes.fromString (String.joinWith "," live <> "\x00" <> String.joinWith "," ext) UTF8)
        )

formatDemandStats :: DemandResult -> String
formatDemandStats demand =
  let
    st = demand.stats
  in
    "[phpurs] purlog demand: live=" <> show st.liveDecls <> "/" <> show st.totalDecls
      <> " dead="
      <> show st.deadDecls
      <> " ext="
      <> show st.liveExtDemanded
      <> " wholeMods="
      <> show st.wholeMods

isModuleNameReachable :: DemandResult -> String -> Boolean
isModuleNameReachable demand dotted =
  if not demand.enabled then true
  else Set.member dotted demand.wholeReachableMods || Map.member dotted demand.reachableDeclsByMod

isModuleReachable :: DemandResult -> Module Ann -> Boolean
isModuleReachable demand (Module m) = isModuleNameReachable demand (unwrap m.name)

isCtorExpr :: Expr Ann -> Boolean
isCtorExpr = case _ of
  ExprConstructor _ _ _ _ -> true
  ExprTypeApp _ inner _ -> isCtorExpr inner
  _ -> false

collectCtorNames :: Array (Bind Ann) -> Set String
collectCtorNames = foldl step Set.empty
  where
  step acc = case _ of
    NonRec (Binding _ (Ident nm) e) -> if isCtorExpr e then Set.insert nm acc else acc
    Rec bs -> foldl (\a (Binding _ (Ident nm) e) -> if isCtorExpr e then Set.insert nm a else a)
      acc
      bs

pruneBind :: (Binding Ann -> Boolean) -> Bind Ann -> Maybe (Bind Ann)
pruneBind keep = case _ of
  NonRec b -> if keep b then Just (NonRec b) else Nothing
  Rec bs ->
    let
      kept = Array.filter keep bs
    in
      if Array.null kept then Nothing else Just (Rec kept)

pruneModuleWithDemand :: DemandResult -> Module Ann -> Module Ann
pruneModuleWithDemand demand mod@(Module m) =
  if not demand.enabled then mod
  else
    let
      dotted = unwrap m.name
      prunedImports = Array.filter (\imp -> isModuleNameReachable demand (unwrap (importName imp)))
        m.imports
    in
      if Set.member dotted demand.wholeReachableMods then
        Module
          ( m
              { imports = prunedImports
              , reExports =
                  Array.filter (\(ReExport (ModuleName rm) _) -> isModuleNameReachable demand rm)
                    m.reExports
              }
          )
      else
        let
          liveSet = fromMaybe Set.empty (Map.lookup dotted demand.reachableDeclsByMod)
          extSet = fromMaybe Set.empty (Map.lookup dotted demand.extDemandedByMod)
          ctorNames = collectCtorNames m.decls
          keepBinding (Binding _ (Ident nm) e) = Set.member nm liveSet || isCtorExpr e
          prunedDecls = Array.mapMaybe (pruneBind keepBinding) m.decls
          prunedExports = Array.filter
            ( \id_@(Ident nm) ->
                Set.member nm extSet || Map.member id_ m.foreign || Set.member nm ctorNames
            )
            m.exports
          prunedReExports = Array.filter
            ( \(ReExport (ModuleName reMod) (Ident reIdent)) ->
                Set.member reIdent extSet && isModuleNameReachable demand reMod
            )
            m.reExports
        in
          Module
            ( m
                { imports = prunedImports
                , decls = prunedDecls
                , exports = prunedExports
                , reExports = prunedReExports
                }
            )

applyDemandToCaptures
  :: forall r
   . DemandResult
  -> Array { core :: Module Ann | r }
  -> Array { core :: Module Ann | r }
applyDemandToCaptures demand captures =
  if not demand.enabled then captures
  else Array.mapMaybe
    ( \entry ->
        if isModuleReachable demand entry.core then
          Just (entry { core = pruneModuleWithDemand demand entry.core })
        else Nothing
    )
    captures
