-- | Select the typed frontend and retain input fingerprints for the PHP cache.
module Main.Inputs (load) where

import Prelude

import Data.Array as Array
import Data.Map as Map
import Data.Maybe (isJust)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, throwError)
import Effect.Class (liftEffect)
import Effect.Exception (error)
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
loadMuInputs options =
  let
    detailed = options.verbose || options.profileBuild
  in
    Metrics.measureDetailed options.quiet detailed "mu frontend" \_ -> do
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
        , verbose: detailed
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
