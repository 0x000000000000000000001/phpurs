-- | Warm in-memory backend caches shared across builds within one daemon workspace.
-- | Every entry is either immutable (`directives`), content-addressed (`stubs`,
-- | `metas`, `impls`), or gated by a verified workspace structural snapshot (`ffi`, `composer`).
module Phpurs.Build.WarmState
  ( CachedComposer
  , CachedPackagePaths
  , WarmBackendState
  , checkComposerCached
  , emptyWarmBackendState
  , loadDirectivesCached
  , recordNativeWarmState
  , resolvePackagePathsCached
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (for_)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.String as String
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff)
import Effect.Class (liftEffect)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Phpurs.Budget (daemonMaxEagerImpls, daemonMaxWarmImpls)
import Phpurs.Build.CacheWire (CachedMeta)
import Phpurs.Build.ComposerDiagnostics (checkComposerDiagnostics)
import Phpurs.Build.FfiDiagnostics (FfiWarning)
import Phpurs.Build.Inputs (ForeignCapture)
import Phpurs.Build.PackagePaths (PackagePaths, resolvePackagePaths)
import Phpurs.Build.Profile as Profile
import Phpurs.Build.StubCache (ModuleStub)
import PureScript.Backend.Optimizer.App (loadDirectives)
import PureScript.Backend.Optimizer.Convert (BackendImplementations)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..))
import PureScript.Backend.Optimizer.Semantics (InlineDirectiveMap)

type CachedPackagePaths =
  { key :: String
  , paths :: PackagePaths
  }

type CachedComposer =
  { key :: String
  , warnings :: Array FfiWarning
  }

type WarmBackendState =
  { directives :: Maybe InlineDirectiveMap
  , stubs :: Maybe { path :: String, entries :: Map String ModuleStub }
  , metas :: Map String CachedMeta
  , impls :: Map String BackendImplementations
  , packagePaths :: Maybe CachedPackagePaths
  , ffiRootsKey :: String
  , ffiByMod :: Map String ForeignCapture
  , composer :: Maybe CachedComposer
  }

emptyWarmBackendState :: WarmBackendState
emptyWarmBackendState =
  { directives: Nothing
  , stubs: Nothing
  , metas: Map.empty
  , impls: Map.empty
  , packagePaths: Nothing
  , ffiRootsKey: ""
  , ffiByMod: Map.empty
  , composer: Nothing
  }

resolvePackagePathsCached
  :: Maybe (Ref WarmBackendState)
  -> Boolean
  -> Maybe String
  -> Array (Module Ann)
  -> Aff PackagePaths
resolvePackagePathsCached mbWarm trustSnapshot mbFfiDir allModules = liftEffect do
  let
    modulePaths = map _.path $ Array.sortWith _.name $
      map (\(Module m) -> { name: unwrap m.name, path: m.path }) allModules
    pkgKey = fromMaybe "" mbFfiDir <> "\x00" <> String.joinWith "\x1f" modulePaths
  cached <- case mbWarm of
    Just r | trustSnapshot -> do
      wb <- Ref.read r
      pure case wb.packagePaths of
        Just cp | cp.key == pkgKey -> Just cp.paths
        _ -> Nothing
    _ -> pure Nothing
  case cached of
    Just paths -> pure paths
    Nothing -> do
      paths <- resolvePackagePaths { ffiDir: mbFfiDir, modulePaths }
      for_ mbWarm \r -> Ref.modify_ (\wb -> wb { packagePaths = Just { key: pkgKey, paths } }) r
      pure paths

loadDirectivesCached :: Maybe (Ref WarmBackendState) -> Aff InlineDirectiveMap
loadDirectivesCached mbWarm = do
  cached <- liftEffect case mbWarm of
    Nothing -> pure Nothing
    Just r -> _.directives <$> Ref.read r
  case cached of
    Just dirs -> pure dirs
    Nothing -> do
      dirs <- loadDirectives
      liftEffect $ for_ mbWarm \r -> Ref.modify_ (\wb -> wb { directives = Just dirs }) r
      pure dirs

checkComposerCached
  :: { warmBackend :: Maybe (Ref WarmBackendState)
     , trustSnapshot :: Boolean
     , allFfiHits :: Boolean
     , profile :: Profile.Profile
     , cwd :: String
     , autoloadPath :: Maybe String
     , composerRoots :: Array String
     , allModules :: Array (Module Ann)
     , captures :: Array { core :: Module Ann, ffi :: ForeignCapture }
     }
  -> Effect (Array FfiWarning)
checkComposerCached cfg = do
  let
    modNames = String.joinWith "," (map (\(Module m) -> unwrap m.name) cfg.allModules)
    compKey = String.joinWith "\x00"
      [ cfg.cwd
      , fromMaybe "" cfg.autoloadPath
      , String.joinWith "\x1f" cfg.composerRoots
      , modNames
      ]
  cached <- case cfg.warmBackend of
    Just r | cfg.trustSnapshot && cfg.allFfiHits -> do
      wb <- Ref.read r
      pure case wb.composer of
        Just c | c.key == compKey -> Just c.warnings
        _ -> Nothing
    _ -> pure Nothing
  case cached of
    Just ws -> pure ws
    Nothing -> do
      ws <- Profile.measureEffect cfg.profile "composer" "" $
        checkComposerDiagnostics
          { cwd: cfg.cwd
          , autoloadPath: cfg.autoloadPath
          , packageRoots: cfg.composerRoots
          , allModules: cfg.allModules
          , captures: cfg.captures
          }
      for_ cfg.warmBackend \r ->
        Ref.modify_ (\wb -> wb { composer = Just { key: compKey, warnings: ws } }) r
      pure ws

recordNativeWarmState
  :: Maybe (Ref WarmBackendState)
  -> Array (Tuple String CachedMeta)
  -> Array { selfKey :: String, meta :: CachedMeta, impls :: BackendImplementations }
  -> Map String BackendImplementations
  -> Effect Unit
recordNativeWarmState mbWarm loadedMetas saved decodedImpls =
  for_ mbWarm \r -> do
    wb <- Ref.read r
    let
      savedMetas = map (\s -> Tuple s.selfKey s.meta) saved
      nextMetas = Map.fromFoldable (loadedMetas <> savedMetas)
      savedImpls =
        if Array.length saved <= daemonMaxEagerImpls then
          Map.fromFoldable (map (\s -> Tuple s.selfKey s.impls) saved)
        else Map.empty
      recentImpls = Map.union savedImpls decodedImpls
      mergedImpls = Map.filterKeys (\k -> Map.member k nextMetas) (Map.union recentImpls wb.impls)
      nextImpls =
        if Map.size mergedImpls <= daemonMaxWarmImpls then mergedImpls
        else Map.filterKeys (\k -> Map.member k nextMetas) recentImpls
    Ref.write (wb { metas = nextMetas, impls = nextImpls }) r
