-- | Select the typed frontend and retain input fingerprints for the PHP cache.
module Main.Inputs (load) where

import Prelude

import Data.Array as Array
import Data.Map as Map
import Data.Maybe (isJust)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff)
import Effect.Class (liftEffect)
import Main.Options (Options)
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Phpurs.Build.Inputs (LoadedInputs, loadInputsWithProfile)
import Phpurs.Build.Profile as Profile
import Phpurs.Build.CacheKey (fingerprintBytes)
import Phpurs.Frontend.Compile (runMuFrontend)
import Phpurs.Frontend.MuHost as MuHost
import Phpurs.Build.Metrics as Metrics

useMuFrontend :: Options -> Effect Boolean
useMuFrontend options =
  if options.spagoMode || not (Array.null options.sources) then pure true
  else if options.fromCorefn then pure false
  else do
    hasYaml <- MuHost.fileExists "spago.yaml"
    if not hasYaml then pure false
    else not <$> MuHost.hasCorefnOutput options.outputDir

loadMuInputs :: Options -> Aff LoadedInputs
loadMuInputs options = Metrics.measureWith options.quiet "mu frontend" \_ -> do
  res <- runMuFrontend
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
    }
  let
    fingerprints = Map.fromFoldable $
      map (\e -> Tuple e.name (fingerprintBytes (Bytes.fromString e.digest UTF8)))
        res.moduleEntries
  pure { modules: res.modules, fingerprints, cacheable: true }

load :: Profile.Profile -> Options -> Aff LoadedInputs
load profile options = do
  useMu <- liftEffect $ useMuFrontend options
  if useMu then loadMuInputs options
  else Metrics.measureWith options.quiet "load TAST + sort" \_ ->
    loadInputsWithProfile profile options.outputDir
