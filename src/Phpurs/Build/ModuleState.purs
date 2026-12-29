-- | Per-module output and one publication path for fresh and restored modules.
module Phpurs.Build.ModuleState
  ( Emission
  , ModuleState
  , BuildRefs
  , newBuildRefs
  , renderModuleState
  , TranslatedModule
  , translateDevModuleState
  , translateModuleStateWithContracts
  , printModuleState
  , withPostPboState
  , supportsEmission
  , publishModuleState
  , publishModuleStateWithProfile
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Effect (Effect)
import Effect.Aff (Aff, throwError)
import Effect.Class (liftEffect)
import Effect.Exception (error)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Phpurs.Build.OutputManifest (OutputKind(..), OutputTracker, newOutputTracker, writeOutput)
import Phpurs.Build.Profile as Profile
import Phpurs.CodeGen (translateDev, translateWithStats)
import Phpurs.Foreign (genForeignModule)
import Phpurs.Foreign.NativeCallbacks (Callbacks)
import Phpurs.Foreign.Traversals (Traversals)
import Phpurs.Frontend.MuHost as MuHost
import Phpurs.PhpAst (PhpFile)
import Phpurs.Printer (printPhpFile)
import Phpurs.Printer.Runtime as Runtime
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (ModuleName)
import PureScript.Backend.Optimizer.PostPboDemand (CachedPostPboState)
import Purlog.Demand (DeclRef)

type Emission = { emitModules :: Boolean, emitBundle :: Boolean }

type ModuleState =
  { backend :: BackendModule
  , arities :: Map String Int
  , modularPhp :: Maybe String
  , bundlePhp :: Maybe String
  , postPboDeclRefs :: Map String (Array DeclRef)
  , postPboWhole :: Boolean
  , postPboLiveDecls :: Set String
  , postPboExtDecls :: Set String
  }

type BuildRefs =
  { bundleContentRef :: Ref String
  , bundleModulesRef :: Ref (Array { name :: ModuleName, code :: String })
  , modularCodeRef :: Ref (Map ModuleName String)
  , outputs :: OutputTracker
  , globalAritiesRef :: Ref (Map String Int)
  }

type TranslatedModule =
  { backend :: BackendModule
  , phpFile :: PhpFile
  , foreignCode :: String
  , foreignErrors :: Array String
  , arities :: Map String Int
  , allArities :: Map String Int
  }

newBuildRefs :: Effect BuildRefs
newBuildRefs = do
  outputs <- newOutputTracker
  bundleContentRef <- Ref.new Runtime.bundleHeader
  bundleModulesRef <- Ref.new []
  modularCodeRef <- Ref.new Map.empty
  globalAritiesRef <- Ref.new Map.empty
  pure { bundleContentRef, bundleModulesRef, modularCodeRef, globalAritiesRef, outputs }

renderModuleState
  :: Emission -> Array (Array String) -> String -> Map String Int -> BackendModule -> ModuleState
renderModuleState modes imports foreignSource currentArities backend =
  printModuleState modes
    ( translateModuleStateWithContracts Set.empty Set.empty imports foreignSource currentArities
        backend
    )

buildTranslatedModule
  :: String -> Map String Int -> BackendModule -> PhpFile -> TranslatedModule
buildTranslatedModule foreignSource currentArities backend phpFile =
  let
    foreignModule = genForeignModule
      { moduleName: backend.name, bindings: backend.foreign, source: foreignSource }
    -- Store this module's contribution, not a copy of the preceding environment.
    arities = Map.union foreignModule.arities phpFile.arities
    allArities = Map.union arities currentArities
  in
    { backend
    , phpFile
    , foreignCode: foreignModule.code
    , foreignErrors: foreignModule.errors
    , arities
    , allArities
    }

translateDevModuleState
  :: Array (Array String)
  -> String
  -> Map String Int
  -> BackendModule
  -> TranslatedModule
translateDevModuleState imports foreignSource currentArities backend =
  buildTranslatedModule foreignSource currentArities backend (translateDev imports backend).file

translateModuleStateWithContracts
  :: Callbacks
  -> Traversals
  -> Array (Array String)
  -> String
  -> Map String Int
  -> BackendModule
  -> TranslatedModule
translateModuleStateWithContracts callbacks traversals imports foreignSource currentArities backend =
  buildTranslatedModule foreignSource currentArities backend
    (translateWithStats callbacks traversals imports backend).file

printModuleState :: Emission -> TranslatedModule -> ModuleState
printModuleState modes { backend, phpFile, foreignCode, arities, allArities } =
  { backend
  , arities
  , modularPhp:
      if modes.emitModules then Just (printPhpFile false foreignCode allArities phpFile)
      else Nothing
  , bundlePhp:
      if modes.emitBundle then Just (printPhpFile true foreignCode allArities phpFile) else Nothing
  , postPboDeclRefs: Map.empty
  , postPboWhole: true
  , postPboLiveDecls: Set.empty
  , postPboExtDecls: Set.empty
  }

-- | Attach unpruned optimizer state and post-PBO demand metadata before
-- | persisting a pruned module state to the cache.
withPostPboState
  :: BackendModule
  -> Map String (Array DeclRef)
  -> CachedPostPboState
  -> ModuleState
  -> ModuleState
withPostPboState unprunedBackend postPboDeclRefs st state =
  state
    { backend = unprunedBackend
    , postPboDeclRefs = postPboDeclRefs
    , postPboWhole = st.postPboWhole
    , postPboLiveDecls = st.postPboLiveDecls
    , postPboExtDecls = st.postPboExtDecls
    }

supportsEmission :: Emission -> ModuleState -> Boolean
supportsEmission modes state =
  (not modes.emitModules || isJust state.modularPhp) &&
    (not modes.emitBundle || isJust state.bundlePhp)

-- | Call exactly once, in builder order, on hits as well as misses. Output write
-- | failures propagate; cache I/O must not catch them or turn them into misses.
publishModuleState :: Emission -> String -> BuildRefs -> ModuleState -> Aff Unit
publishModuleState = publishModuleStateWithProfile Profile.disabled

publishModuleStateWithProfile
  :: Profile.Profile -> Emission -> String -> BuildRefs -> ModuleState -> Aff Unit
publishModuleStateWithProfile profile modes outputDir refs state = do
  unless (supportsEmission modes state) $ throwError $ error "Incomplete PHP module state"
  let name = state.backend.name
  mkRes <- Profile.measureAff profile "php.mkdir" (unwrap name) \_ ->
    liftEffect $ MuHost.mkdirAll (outputDir <> "/" <> unwrap name)
  unless mkRes.ok $ throwError $ error mkRes.error
  liftEffect $ Ref.modify_ (Map.union state.arities) refs.globalAritiesRef
  when modes.emitBundle case state.bundlePhp of
    Just code -> liftEffect do
      Ref.modify_ (\previous -> previous <> code <> "\n") refs.bundleContentRef
      Ref.modify_ (\previous -> Array.snoc previous { name: state.backend.name, code })
        refs.bundleModulesRef
    Nothing -> pure unit
  when modes.emitModules case state.modularPhp of
    Just code -> do
      liftEffect $ Ref.modify_ (Map.insert name code) refs.modularCodeRef
      Profile.measureAff profile "php.write" (unwrap name) \_ ->
        writeOutput refs.outputs outputDir ModularOutput (unwrap name <> "/index.php") code
    Nothing -> pure unit
