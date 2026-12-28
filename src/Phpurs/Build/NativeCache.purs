-- | Observation-driven persistent disk cache (v2) for the native Go host.
-- | Preloads small metadata sections in parallel, promotes prefix hits directly
-- | to PBO restored headers, and validates post-edit candidates via early cutoff.
module Phpurs.Build.NativeCache
  ( NativeSession
  , LoadedEntry
  , PreloadedBuild
  , cacheCorruptMarker
  , prepareNativeCache
  , preloadBuild
  , preloadBuildWithWarm
  , publishOwnerImplHashes
  , publishOwnerArities
  , validateCandidate
  , loadCachedImpls
  , loadCachedPhpOrFail
  , recordDiskStat
  , flushCacheIndex
  , storeFreshModules
  , module StoreExports
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (all, foldM)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust, isNothing, maybe)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (for_)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console as Console
import Effect.Exception (error, throwException)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Phpurs.Build.CacheBin as Bin
import Phpurs.Build.CacheKey (ModuleInput)
import Phpurs.Build.CacheWire
  ( CachedMeta
  , CachedPhp
  , ImplHash
  , decodeImpls
  , decodeMeta
  , decodePhp
  , emptyHeaderModule
  )
import Phpurs.Build.ModuleState (Emission)
import Phpurs.Build.NativeCache.Store (FreshSaveInput, NativeContext, SavedModule) as StoreExports
import Phpurs.Build.NativeCache.Store as Store
import Phpurs.Build.Parallel as Parallel
import Phpurs.Frontend.MuHost.Fs as MuFs
import PureScript.Backend.Optimizer.Convert (BackendImplementations, BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Observation as Observation
import PureScript.Backend.Optimizer.Semantics (EvalRef(..), InlineDirectiveMap)
import PureScript.Backend.Optimizer.Semantics as Semantics

cacheCorruptMarker :: String
cacheCorruptMarker = "__PHPURS_NATIVE_CACHE_CORRUPT__"

type NativeSession =
  { directory :: String
  , outputDir :: String
  , emission :: Emission
  , baseDirectives :: InlineDirectiveMap
  , selfKeys :: Map String String
  , orderedNames :: Array String
  , indexByName :: Map String Int
  , recordSummary :: { hits :: Int, misses :: Int, stores :: Int } -> Effect Unit
  , report :: Effect Unit
  }

type LoadedEntry =
  { name :: String
  , selfKey :: String
  , meta :: CachedMeta
  , diskOk :: Boolean
  }

type PreloadedBuild =
  { index :: Bin.CacheIndex
  , live :: Bin.LiveState
  , implMemo :: Bin.ImplMemo
  , warmImpls :: Map String BackendImplementations
  , decodedImpls :: Ref (Map String BackendImplementations)
  , decodedLock :: MuFs.MuLock
  , loaded :: Map String LoadedEntry
  , restoredHeaders :: Map String BackendModule
  , candidates :: Map String LoadedEntry
  , schedulingHints :: Map String (Array String)
  , provenHits :: Set String
  }

prepareNativeCache
  :: Store.NativeContext -> Either String (Array ModuleInput) -> Effect (Maybe NativeSession)
prepareNativeCache ctx inputs = case inputs >>= Store.planSelfKeys ctx of
  Left reason -> Console.error ("[phpurs] cache disabled: " <> reason) *> pure Nothing
  Right planned -> do
    summaryRef <- Ref.new Nothing
    let
      report = Ref.read summaryRef >>= case _ of
        Nothing -> pure unit
        Just s -> Console.error $ "[phpurs] cache: " <> show s.hits <> " hits, "
          <> show s.misses
          <> " misses, "
          <> show s.stores
          <> " stores"
    pure $ Just
      { directory: ctx.outputDir <> "/.phpurs-cache"
      , outputDir: ctx.outputDir
      , emission: ctx.emission
      , baseDirectives: ctx.baseDirectives
      , selfKeys: planned.selfKeys
      , orderedNames: planned.orderedNames
      , indexByName: planned.indexByName
      , recordSummary: \s -> Ref.write (Just s) summaryRef
      , report
      }

metaSupportsEmission :: Emission -> CachedMeta -> Boolean
metaSupportsEmission em meta =
  (not em.emitModules || (meta.hasModular && meta.modularSha /= ""))
    && (not em.emitBundle || meta.hasBundle)

preloadBuild :: Int -> NativeSession -> Effect PreloadedBuild
preloadBuild jobs session = preloadBuildWithWarm jobs Map.empty Map.empty session

preloadBuildWithWarm
  :: Int
  -> Map String CachedMeta
  -> Map String BackendImplementations
  -> NativeSession
  -> Effect PreloadedBuild
preloadBuildWithWarm jobs warmMetas warmImpls session = do
  index <- Bin.openCacheIndex session.directory session.outputDir
  live <- Bin.newLiveState
  implMemo <- Bin.newImplMemo
  decodedImpls <- Ref.new Map.empty
  decodedLock <- MuFs.newMuLock
  entries <- Parallel.parMapEffect jobs (loadOne index) session.orderedNames
  let loaded = Map.fromFoldable (Array.mapMaybe (\mb -> map (\e -> Tuple e.name e) mb) entries)
  promotePrefix session index live implMemo warmImpls decodedImpls decodedLock loaded
  where
  loadOne index name = case Map.lookup name session.selfKeys of
    Nothing -> pure Nothing
    Just selfKey -> do
      mbMeta <- case Map.lookup selfKey warmMetas of
        Just cached | cached.moduleName == name -> pure (Just cached)
        _ -> do
          bytes <- Bin.loadCacheMetaIndexed index session.directory selfKey name
          decodeMeta bytes
      case mbMeta of
        Just meta | meta.moduleName == name && metaSupportsEmission session.emission meta -> do
          diskOk <-
            if session.emission.emitModules && not session.emission.emitBundle then
              Bin.fileMatchesSha256Indexed index session.outputDir (name <> "/index.php")
                meta.modularSha
            else pure false
          pure (Just { name, selfKey, meta, diskOk })
        _ -> pure Nothing

promotePrefix
  :: NativeSession
  -> Bin.CacheIndex
  -> Bin.LiveState
  -> Bin.ImplMemo
  -> Map String BackendImplementations
  -> Ref (Map String BackendImplementations)
  -> MuFs.MuLock
  -> Map String LoadedEntry
  -> Effect PreloadedBuild
promotePrefix session index live implMemo warmImpls decodedImpls decodedLock loaded =
  go 0
    { proven: Set.empty
    , headers: Map.empty
    , candidates: Map.empty
    , hints: Map.empty
    }
  where
  n = Array.length session.orderedNames
  go idx acc
    | idx >= n = pure
        { index
        , live
        , implMemo
        , warmImpls
        , decodedImpls
        , decodedLock
        , loaded
        , restoredHeaders: acc.headers
        , candidates: acc.candidates
        , schedulingHints: acc.hints
        , provenHits: acc.proven
        }
    | otherwise = case Array.index session.orderedNames idx of
        Nothing -> go (idx + 1) acc
        Just name -> case Map.lookup name loaded of
          Nothing -> go (idx + 1) acc
          Just entry -> do
            ok <- canProvePrefix session live acc.proven idx entry.meta
            if ok then do
              publishOwnerImplHashes live name entry.meta.implHashes
              publishOwnerArities live name entry.meta.arities
              Bin.recordHit live name
              go (idx + 1)
                ( acc
                    { proven = Set.insert name acc.proven
                    , headers =
                        Map.insert name (emptyHeaderModule (ModuleName name) entry.meta.directives)
                          acc.headers
                    }
                )
            else
              go (idx + 1)
                ( acc
                    { candidates = Map.insert name entry acc.candidates
                    , hints = Map.insert name (candidateOwners entry.meta) acc.hints
                    }
                )

canProvePrefix
  :: NativeSession
  -> Bin.LiveState
  -> Set String
  -> Int
  -> CachedMeta
  -> Effect Boolean
canProvePrefix session live proven idx meta =
  if not (all checkDir meta.readDirectives) then pure false
  else do
    implsOk <- checkImpls 0
    if not implsOk then pure false
    else checkArities 0
  where
  isEarlier owner = maybe false (_ < idx) (Map.lookup owner session.indexByName)
  checkDir rd
    | isEarlier rd.owner = Set.member rd.owner proven
    | otherwise =
        let
          ref = EvalExtern (Qualified (Just (ModuleName rd.owner)) (Ident rd.ident))
        in
          Semantics.lookupDirective ref session.baseDirectives == rd.expected
  checkImpls i = case Array.index meta.readImpls i of
    Nothing -> pure true
    Just ri ->
      if isEarlier ri.owner then
        if Set.member ri.owner proven then do
          h <- Bin.lookupImplHash live ri.owner ri.ident
          if h == ri.expectedHash then checkImpls (i + 1) else pure false
        else pure false
      else if ri.expectedHash == "" then checkImpls (i + 1)
      else pure false
  checkArities i = case Array.index meta.readArities i of
    Nothing -> pure true
    Just ra ->
      if isEarlier ra.owner then
        if Set.member ra.owner proven then do
          ok <- Bin.checkOwnerArity live ra.owner ra.key (isJust ra.expected)
            (fromMaybe 0 ra.expected)
          if ok then checkArities (i + 1) else pure false
        else pure false
      else if isNothing ra.expected then checkArities (i + 1)
      else pure false

candidateOwners :: CachedMeta -> Array String
candidateOwners meta =
  Array.nub $ map _.owner meta.readImpls <> map _.owner meta.readDirectives <> map _.owner
    meta.readArities

publishOwnerImplHashes :: Bin.LiveState -> String -> Array ImplHash -> Effect Unit
publishOwnerImplHashes live owner hashes =
  Bin.setOwnerImplHashes live owner (map _.ident hashes) (map _.hash hashes)

publishOwnerArities :: Bin.LiveState -> String -> Map String Int -> Effect Unit
publishOwnerArities live owner arities =
  let
    pairs = Map.toUnfoldable arities :: Array (Tuple String Int)
  in
    Bin.setOwnerArities live owner (map (\(Tuple k _) -> k) pairs) (map (\(Tuple _ v) -> v) pairs)

validateCandidate
  :: NativeSession
  -> PreloadedBuild
  -> Int
  -> ModuleName
  -> Observation.View
  -> Effect (Maybe BackendModule)
validateCandidate session preloaded curIdx modName view =
  case Map.lookup (unwrap modName) preloaded.candidates of
    Nothing -> pure Nothing
    Just entry -> do
      let
        name = entry.name
        meta = entry.meta
        isEarlier owner = maybe false (_ < curIdx) (Map.lookup owner session.indexByName)
      awaitUnavailable view (Array.filter isEarlier (candidateOwners meta))
      waiting <- view.pending
      if waiting then pure (Just (emptyHeaderModule modName meta.directives))
      else do
        matched <- verifyMetaReads preloaded.live view isEarlier meta
        waitingAfter <- view.pending
        if waitingAfter then pure (Just (emptyHeaderModule modName meta.directives))
        else if matched then do
          publishOwnerImplHashes preloaded.live name meta.implHashes
          publishOwnerArities preloaded.live name meta.arities
          Bin.recordHit preloaded.live name
          pure (Just (emptyHeaderModule modName meta.directives))
        else pure Nothing

awaitUnavailable :: Observation.View -> Array String -> Effect Unit
awaitUnavailable view owners = do
  touchRef <- Ref.new 0
  for_ owners \owner ->
    unless (view.availableOwner owner) do
      let found = isJust (view.directive (Qualified (Just (ModuleName owner)) (Ident "")))
      Ref.modify_ (\c -> c + if found then 1 else 2) touchRef

verifyMetaReads
  :: Bin.LiveState -> Observation.View -> (String -> Boolean) -> CachedMeta -> Effect Boolean
verifyMetaReads live view isEarlier meta = do
  implsOk <- foldM checkImpl true meta.readImpls
  if not implsOk || not (all checkDir meta.readDirectives) then pure false
  else foldM checkArity true meta.readArities
  where
  checkImpl false _ = pure false
  checkImpl true ri
    | isEarlier ri.owner = (_ == ri.expectedHash) <$> Bin.lookupImplHash live ri.owner ri.ident
    | otherwise = pure (ri.expectedHash == "")
  checkDir rd =
    view.directive (Qualified (Just (ModuleName rd.owner)) (Ident rd.ident)) == rd.expected
  checkArity false _ = pure false
  checkArity true ra
    | isEarlier ra.owner =
        Bin.checkOwnerArity live ra.owner ra.key (isJust ra.expected) (fromMaybe 0 ra.expected)
    | otherwise = pure (isNothing ra.expected)

loadCachedImpls :: NativeSession -> PreloadedBuild -> String -> Effect BackendImplementations
loadCachedImpls session preloaded ownerName =
  Bin.getOrLoad preloaded.implMemo ownerName \_ ->
    case Map.lookup ownerName preloaded.loaded of
      Nothing -> throwException (error ("Missing native cache entry for " <> ownerName))
      Just entry -> case Map.lookup entry.selfKey preloaded.warmImpls of
        Just cached -> pure cached
        Nothing -> do
          bytes <- Bin.loadCacheImpl session.directory entry.selfKey ownerName
          decodeImpls bytes >>= case _ of
            Just impls -> do
              MuFs.withMuLock preloaded.decodedLock \_ ->
                Ref.modify_ (Map.insert entry.selfKey impls) preloaded.decodedImpls
              pure impls
            Nothing -> do
              Bin.removeCacheFile session.directory entry.selfKey
              throwException (error cacheCorruptMarker)

loadCachedPhpOrFail :: NativeSession -> LoadedEntry -> Effect CachedPhp
loadCachedPhpOrFail session entry = do
  bytes <- Bin.loadCachePhp session.directory entry.selfKey entry.name
  decodePhp bytes >>= case _ of
    Just php -> pure php
    Nothing -> do
      Bin.removeCacheFile session.directory entry.selfKey
      throwException (error cacheCorruptMarker)

recordDiskStat :: NativeSession -> PreloadedBuild -> String -> String -> Effect Unit
recordDiskStat session preloaded relPath sha =
  Bin.recordDiskStat preloaded.index session.outputDir relPath sha

flushCacheIndex :: NativeSession -> PreloadedBuild -> Effect Unit
flushCacheIndex session preloaded =
  let
    activeKeys = Array.mapMaybe (\n -> Map.lookup n session.selfKeys) session.orderedNames
    activeRelPaths = map (\n -> n <> "/index.php") session.orderedNames
  in
    Bin.flushCacheIndex preloaded.index session.directory activeKeys activeRelPaths

storeFreshModules
  :: Int
  -> NativeSession
  -> PreloadedBuild
  -> Boolean
  -> Array Store.FreshSaveInput
  -> Effect { count :: Int, saved :: Array Store.SavedModule }
storeFreshModules jobs session preloaded =
  Store.storeFreshModules jobs preloaded.index session.directory session.selfKeys preloaded.live
