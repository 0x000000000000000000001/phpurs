-- | Connect a complete captured key plan to the optional module-state store.
module Phpurs.Build.Cache
  ( CacheSession
  , MemoryCache
  , disabled
  , prepareCacheWithMemory
  ) where

import Prelude

import Data.Either (Either(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isNothing)
import Data.Newtype (unwrap)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Phpurs.Build.CacheKey (BuildContext, Fingerprint, ModuleInput, fingerprintString, planKeys)
import Phpurs.Build.ModuleCache
  ( CacheHooks
  , loadModuleState
  , persistentCacheSupported
  , saveModuleState
  )
import Phpurs.Build.ModuleState (Emission, ModuleState, supportsEmission)
import PureScript.Backend.Optimizer.CoreFn (ModuleName)

type CacheSession =
  { hooks :: CacheHooks
  , sync ::
      Maybe
        { load :: ModuleName -> Effect (Maybe ModuleState)
        , store :: ModuleState -> Effect Unit
        }
  , report :: Effect Unit
  }

type MemoryCache = Ref (Map String ModuleState)

-- | No-op cache session. Keep `sync: Just ...` intentionally so `Main.Generate`
-- | can still use the parallel build pipeline under `--no-cache` (unlike an
-- | explicit test `CacheHooks` override, which passes `sync: Nothing`).
disabled :: CacheSession
disabled =
  { hooks: { load: \_ -> pure Nothing, store: \_ -> pure unit }
  , sync: Just { load: \_ -> pure Nothing, store: \_ -> pure unit }
  , report: pure unit
  }

prepareCacheWithMemory
  :: Maybe MemoryCache -> BuildContext -> Either String (Array ModuleInput) -> Effect CacheSession
prepareCacheWithMemory mbMem context inputs = do
  diskSupported <- persistentCacheSupported
  if not diskSupported && isNothing mbMem then pure disabled
  else case inputs >>= planKeys context of
    Left reason -> do
      Console.error $ "[phpurs] cache disabled: " <> reason
      pure disabled
    Right plan -> do
      counts <- Ref.new { hits: 0, misses: 0, stores: 0 }
      let
        keys = Map.fromFoldable (map (\entry -> Tuple entry.name entry.key) plan.modules)
        directory = context.options.outputDir <> "/.phpurs-cache"
        emission =
          { emitModules: context.options.emitModules, emitBundle: context.options.emitBundle }
        loadSync name = do
          result <- case Map.lookup (unwrap name) keys of
            Nothing -> pure Nothing
            Just key -> loadEntry diskSupported mbMem directory emission key name
          Ref.modify_
            ( \c -> case result of
                Just _ -> c { hits = c.hits + 1 }
                Nothing -> c { misses = c.misses + 1 }
            )
            counts
          pure result
        storeSync state = case Map.lookup (unwrap state.backend.name) keys of
          Nothing -> pure unit
          Just key -> do
            saved <- storeEntry diskSupported mbMem directory key state
            when saved $ Ref.modify_ (\c -> c { stores = c.stores + 1 }) counts
        load = liftEffect <<< loadSync
        store = liftEffect <<< storeSync
        report = do
          c <- Ref.read counts
          Console.error $ "[phpurs] cache: " <> show c.hits <> " hits, " <> show c.misses
            <> " misses, "
            <> show c.stores
            <> " stores"
      pure { hooks: { load, store }, sync: Just { load: loadSync, store: storeSync }, report }

loadEntry
  :: Boolean
  -> Maybe MemoryCache
  -> String
  -> Emission
  -> Fingerprint
  -> ModuleName
  -> Effect (Maybe ModuleState)
loadEntry diskSupported mbMem directory emission key moduleName = do
  let keyStr = fingerprintString key
  memHit <- case mbMem of
    Nothing -> pure Nothing
    Just ref -> do
      entries <- Ref.read ref
      pure case Map.lookup keyStr entries of
        Just st | supportsEmission emission st -> Just st
        _ -> Nothing
  case memHit of
    Just st -> pure (Just st)
    Nothing
      | not diskSupported -> pure Nothing
      | otherwise -> do
          diskHit <- loadModuleState { directory, key, moduleName, emission }
          case diskHit, mbMem of
            Just st, Just ref -> Ref.modify_ (Map.insert keyStr st) ref *> pure (Just st)
            _, _ -> pure diskHit

storeEntry
  :: Boolean -> Maybe MemoryCache -> String -> Fingerprint -> ModuleState -> Effect Boolean
storeEntry diskSupported mbMem directory key state = do
  let keyStr = fingerprintString key
  case mbMem of
    Nothing -> pure unit
    Just ref -> Ref.modify_ (Map.insert keyStr state) ref
  saved <- if diskSupported then saveModuleState directory key state else pure false
  pure case mbMem of
    Just _ -> true
    Nothing -> saved
