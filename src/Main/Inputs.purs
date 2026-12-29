-- | Select the typed frontend and retain input fingerprints and lazy
-- | materialization hooks for the PHP cache.
module Main.Inputs (load) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl, for_)
import Data.List (List)
import Data.List as List
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, throwError)
import Effect.Class (liftEffect)
import Effect.Exception (error)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Main.Options (Options)
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Phpurs.Build.CacheKey (fingerprintBytes)
import Phpurs.Build.Inputs (LoadedInputs, loadInputsWithProfile)
import Phpurs.Build.Metrics as Metrics
import Phpurs.Build.Profile as Profile
import Phpurs.Build.StubCache as StubCache
import Phpurs.Build.WarmState (WarmBackendState)
import Phpurs.Frontend.Compile
  ( DaemonWarmState
  , FrontendConfig
  , LazyFrontendResult
  , runMuFrontend
  , runMuFrontendLazy
  )
import Phpurs.Frontend.MuHost as MuHost
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..))
import PureScript.Backend.Optimizer.CoreFn.Sort (sortModules)
import Purlog.Demand (ModuleFacts)

useMuFrontend :: Options -> Effect Boolean
useMuFrontend options =
  if options.spagoMode || not (Array.null options.sources) then pure true
  else if options.fromCorefn then pure false
  else do
    hasYaml <- MuHost.fileExists "spago.yaml"
    if not hasYaml then pure false
    else not <$> MuHost.hasCorefnOutput options.outputDir

loadMuInputs
  :: Maybe (Ref DaemonWarmState)
  -> Maybe (Ref WarmBackendState)
  -> Boolean
  -> Options
  -> Aff LoadedInputs
loadMuInputs mbWarmRef mbBackendRef lazyEligible options = do
  warmState <- liftEffect case mbWarmRef of
    Nothing -> pure { muCache: Nothing, project: Nothing }
    Just r -> Ref.read r
  let
    detailed = options.verbose || options.profileBuild
    cfg =
      { workspaceDir: "."
      , spagoMode: options.spagoMode || Array.null options.sources
      , spagoTest: options.spagoTest
      , spagoPackage: options.spagoPackage
      , sources: options.sources
      , outputDir: options.outputDir
      , emitTcorefn: options.emitTcorefn
      , forceBuild: options.forceBuild
      , jsonErrors: options.jsonErrors
      , censorCodes: options.censorCodes
      , strictWarnings: options.strictWarnings
      , mainModule: options.args.mbMainModule
      , pruneToMain: isJust options.args.mbMainModule && not options.emitTcorefn
      , quiet: options.quiet
      , verbose: detailed
      , warmCache: warmState.muCache
      , cachedProject: warmState.project
      }
  Metrics.measureDetailed options.quiet detailed "mu frontend" \_ ->
    if not lazyEligible then do
      res <- runMuFrontend cfg
      liftEffect $ for_ mbWarmRef \r ->
        Ref.write { muCache: res.warmCache, project: Just res.spagoProject } r
      let
        fingerprints = Map.fromFoldable $
          map (\e -> Tuple e.name (fingerprintBytes (Bytes.fromString e.digest UTF8)))
            res.moduleEntries
      pure
        { modules: res.modules
        , fingerprints
        , demandFacts: Map.empty
        , cacheable: true
        , prepareFresh: pure
        , materializeAll: pure
        }
    else loadMuInputsLazy mbWarmRef mbBackendRef options cfg

loadMuInputsLazy
  :: Maybe (Ref DaemonWarmState)
  -> Maybe (Ref WarmBackendState)
  -> Options
  -> FrontendConfig
  -> Aff LoadedInputs
loadMuInputsLazy mbWarmRef mbBackendRef options cfg = do
  lazy <- runMuFrontendLazy cfg
  liftEffect $ for_ mbWarmRef \r ->
    Ref.write { muCache: lazy.warmCache, project: Just lazy.spagoProject } r
  let
    stubsPath = options.outputDir <> "/.mu-cache/phpurs-stubs-v2.bin"
    entryByName = Map.fromFoldable (map (\e -> Tuple e.name e) lazy.moduleEntries)
  diskStubs <- liftEffect $ loadStubsCached mbBackendRef stubsPath
  eagerMat <- lazy.materializeKeys (missingStubKeys lazy entryByName diskStubs)
  let
    realMap = Map.union lazy.compiledMap eagerMat
    updatedStubs = mergeStubs entryByName diskStubs realMap
  liftEffect do
    when (not (Map.isEmpty realMap)) $ StubCache.saveStubs stubsPath updatedStubs
    for_ mbBackendRef \r ->
      Ref.modify_ (\wb -> wb { stubs = Just { path: stubsPath, entries: updatedStubs } }) r
  let
    built = Array.mapMaybe (buildOne realMap entryByName updatedStubs) lazy.orderedKeys
    placeholderNames = Set.fromFoldable $
      Array.mapMaybe
        (\(Tuple (Module m) isStub) -> if isStub then Just (unwrap m.name) else Nothing)
        built
    fingerprints = Map.fromFoldable $
      map (\e -> Tuple e.name (fingerprintBytes (Bytes.fromString e.digest UTF8)))
        lazy.moduleEntries
    hooks = makeLazyHooks lazy placeholderNames
  pure
    { modules: sortModules (List.fromFoldable (map (\(Tuple m _) -> m) built))
    , fingerprints
    , demandFacts: collectStubFacts updatedStubs built
    , cacheable: true
    , prepareFresh: hooks.prepareFresh
    , materializeAll: hooks.materializeAll
    }
  where
  buildOne realMap entryByName stubs k = case Map.lookup k realMap of
    Just mod -> Just (Tuple mod false)
    Nothing -> case Map.lookup k entryByName, Map.lookup k stubs of
      Just e, Just s -> Just (Tuple (StubCache.makePlaceholderModule e s) true)
      _, _ -> Nothing

missingStubKeys
  :: forall r
   . LazyFrontendResult
  -> Map.Map String { digest :: String | r }
  -> Map.Map String StubCache.ModuleStub
  -> Array String
missingStubKeys lazy entryByName diskStubs =
  Array.filter
    ( \k -> not (Map.member k lazy.compiledMap) &&
        case Map.lookup k entryByName, Map.lookup k diskStubs of
          Just e, Just s | s.digest == e.digest -> false
          _, _ -> true
    )
    lazy.orderedKeys

mergeStubs
  :: forall r
   . Map.Map String { digest :: String | r }
  -> Map.Map String StubCache.ModuleStub
  -> Map.Map String (Module Ann)
  -> Map.Map String StubCache.ModuleStub
mergeStubs entryByName diskStubs realMap =
  foldl
    ( \acc (Tuple k mod) -> case Map.lookup k entryByName of
        Just e -> Map.insert k (StubCache.extractStub e.digest mod) acc
        Nothing -> acc
    )
    diskStubs
    (Map.toUnfoldable realMap :: Array _)

collectStubFacts
  :: Map.Map String StubCache.ModuleStub
  -> Array (Tuple (Module Ann) Boolean)
  -> Map.Map String ModuleFacts
collectStubFacts stubs = Map.fromFoldable <<< Array.mapMaybe \(Tuple (Module m) _) ->
  map (\s -> Tuple (unwrap m.name) (StubCache.stubToModuleFacts s))
    (Map.lookup (unwrap m.name) stubs)

makeLazyHooks
  :: LazyFrontendResult
  -> Set String
  -> { prepareFresh :: Module Ann -> Aff (Module Ann)
     , materializeAll :: List (Module Ann) -> Aff (List (Module Ann))
     }
makeLazyHooks lazy placeholderNames = { prepareFresh, materializeAll }
  where
  prepareFresh mod@(Module m) =
    if not (Set.member (unwrap m.name) placeholderNames) then pure mod
    else liftEffect (lazy.materializeOne (unwrap m.name)) >>= case _ of
      Left err -> throwError (error err)
      Right actual -> pure actual
  materializeAll mods =
    let
      missing = Array.filter (\k -> Set.member k placeholderNames)
        (map (\(Module m) -> unwrap m.name) (Array.fromFoldable mods))
    in
      if Array.null missing then pure mods
      else do
        mat <- lazy.materializeKeys missing
        traverse
          ( \mod@(Module m) ->
              if not (Set.member (unwrap m.name) placeholderNames) then pure mod
              else case Map.lookup (unwrap m.name) mat of
                Just actual -> pure actual
                Nothing -> throwError (error ("Missing materialized module: " <> unwrap m.name))
          )
          mods

loadStubsCached
  :: Maybe (Ref WarmBackendState) -> String -> Effect (Map.Map String StubCache.ModuleStub)
loadStubsCached mbBackendRef stubsPath = case mbBackendRef of
  Nothing -> StubCache.loadStubs stubsPath
  Just r -> do
    wb <- Ref.read r
    case wb.stubs of
      Just s | s.path == stubsPath -> pure s.entries
      _ -> StubCache.loadStubs stubsPath

load
  :: Maybe (Ref DaemonWarmState)
  -> Maybe (Ref WarmBackendState)
  -> Profile.Profile
  -> Boolean
  -> Options
  -> Aff LoadedInputs
load mbWarmRef mbBackendRef profile lazyEligible options = do
  useMu <- liftEffect $ useMuFrontend options
  if useMu then loadMuInputs mbWarmRef mbBackendRef lazyEligible options
  else do
    when (not options.fromCorefn && not options.explicitOutputDir) do
      hasOut <- liftEffect $ MuHost.fileExists options.outputDir
      when (not hasOut)
        $ throwError
        $ error
            ( "no spago.yaml, --sources, or pre-generated " <> options.outputDir
                <>
                  "/ found in this directory. Run 'phpurs init <dir>' to create a starter project, or 'phpurs --help' for usage."
            )
    Metrics.measureDetailed options.quiet (options.verbose || options.profileBuild)
      "load TAST + sort"
      \_ ->
        loadInputsWithProfile profile options.outputDir
