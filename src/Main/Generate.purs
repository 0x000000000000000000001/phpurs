-- | Restore cached modules or optimize, translate and publish fresh PHP modules.
module Main.Generate (generate) where

import Prelude

import Data.Array as Array
import Data.List (List)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Effect.Aff (Aff, throwError)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (error)
import Effect.Ref as Ref
import Main.Options (Options)
import Main.Prepare (Prepared)
import Phpurs.AstMetrics (countModuleNodes)
import Phpurs.BuildProfile as Profile
import Phpurs.Metrics as Metrics
import Phpurs.ModuleState
  ( publishModuleStateWithProfile
  , printModuleState
  , translateDevModuleState
  , translateModuleStateWithContracts
  , supportsEmission
  )
import Phpurs.PurmetaBudget as PurmetaBudget
import Phpurs.PurmetaProfile (withProfile)
import PureScript.Backend.Optimizer.Builder (buildModulesWithObservationAndProfile)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ann, Module(..), ModuleName, importName)
import PureScript.Backend.Optimizer.Semantics (OptimizationProfile(..))
import PureScript.Backend.Optimizer.Semantics.Foreign (coreForeignSemantics)

type Context =
  { profile :: Profile.Profile
  , options :: Options
  , prepared :: Prepared
  }

restoreModule :: Context -> ModuleName -> Aff (Maybe BackendModule)
restoreModule { profile, options, prepared } moduleName = do
  let name = unwrap moduleName
  restored <- Profile.measureAff profile "cache.load" name \_ -> prepared.cache.hooks.load
    moduleName
  case restored of
    Just state
      | state.backend.name == moduleName && supportsEmission options.emission state -> do
          liftEffect $ Profile.restoredModule profile name
          publishModuleStateWithProfile profile options.emission options.outputDir prepared.refs
            state
          pure (Just state.backend)
    _ -> do
      liftEffect $ Profile.beginOptimization profile name
      pure Nothing

emitModule :: Context -> Module Ann -> BackendModule -> Aff Unit
emitModule { profile, options, prepared } (Module coreFnMod) backendMod = do
  liftEffect $ Profile.endOptimization profile
  let modNameStr = unwrap backendMod.name
  when options.verbose $ Profile.measureAff profile "diagnostics" modNameStr \_ -> do
    let totalNodes = countModuleNodes backendMod
    liftEffect $ Console.log $ "Generating PHP code for " <> modNameStr
      <> " (Total AST Nodes: "
      <> show totalNodes
      <> ")"
  let
    importsArray = map (\i -> String.split (Pattern ".") (unwrap (importName i)))
      coreFnMod.imports
    foreignSource = fromMaybe "" (Map.lookup backendMod.name prepared.foreignSources)
  currentArities <- liftEffect $ Ref.read prepared.refs.globalAritiesRef
  translated <- liftEffect $ Profile.measurePure profile "translate" modNameStr \_ ->
    if options.devMode then
      translateDevModuleState importsArray foreignSource currentArities backendMod
    else
      translateModuleStateWithContracts prepared.nativeCallbacks prepared.traversals importsArray
        foreignSource
        currentArities
        backendMod
  when (not (Array.null translated.foreignErrors)) $
    throwError (error (String.joinWith "\n" translated.foreignErrors))
  state <- liftEffect $ Profile.measurePure profile "print" modNameStr \_ ->
    printModuleState options.emission translated
  publishModuleStateWithProfile profile options.emission options.outputDir prepared.refs state
  Profile.measureAff profile "cache.store" modNameStr \_ -> prepared.cache.hooks.store state

generate :: Profile.Profile -> Options -> Prepared -> List (Module Ann) -> Aff Unit
generate profile options prepared modules = do
  let
    context = { profile, options, prepared }
    optProfile = if options.devMode then Dev else Release
  Metrics.measureWith options.quiet "optimize + emit" \_ ->
    PurmetaBudget.withBudget options.purmetaBudget
      $ withProfile options.profilePurmeta
      $ buildModulesWithObservationAndProfile
          optProfile
          Nothing
          (\_ _ _ -> pure unit)
          { directives: prepared.directives
          , rewriteLimit: options.rewriteLimit
          , analyzeCustom: \_ _ -> Nothing
          , foreignSemantics: coreForeignSemantics
          , traceIdents: Set.empty
          , onPrepareModule: \_ m -> pure m
          , onSkipModule: \_ (Module m) -> restoreModule context m.name
          , onCodegenModule: \_ core backend _ -> emitModule context core backend
          }
          modules
