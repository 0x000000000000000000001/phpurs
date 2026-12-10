-- | Host-backed parallelism primitives (Go goroutines on native, sequential on JS).
module Phpurs.Build.Parallel
  ( JobPool
  , Future
  , FutureMap
  , defaultJobs
  , newJobPool
  , forkRaw
  , completeJob
  , failJob
  , awaitJob
  , spawnFuture
  , resolvedFuture
  , awaitFuture
  , newFutureMap
  , putFuture
  , takeOrSpawnFuture
  , parMapEffect
  ) where

import Prelude

import Effect (Effect)

foreign import data JobPool :: Type
foreign import data AnyFuture :: Type
foreign import data AnyFutureMap :: Type

newtype Future :: Type -> Type
newtype Future a = Future AnyFuture

newtype FutureMap :: Type -> Type
newtype FutureMap a = FutureMap AnyFutureMap

foreign import defaultJobs :: Effect Int
foreign import newJobPool :: Int -> Effect JobPool
foreign import forkRaw :: JobPool -> Effect Unit -> Effect Unit
foreign import completeJobImpl :: forall a. JobPool -> a -> Effect Unit
foreign import failJob :: JobPool -> String -> Effect Unit
foreign import awaitJobImpl :: forall a. JobPool -> Effect a
foreign import spawnFutureImpl :: forall a. JobPool -> (Unit -> Effect a) -> Effect AnyFuture
foreign import resolvedFutureImpl :: forall a. a -> Effect AnyFuture
foreign import awaitFutureImpl :: forall a. AnyFuture -> Effect a
foreign import newFutureMapImpl :: Effect AnyFutureMap
foreign import putFutureImpl :: AnyFutureMap -> Int -> AnyFuture -> Effect Unit
foreign import takeOrSpawnFutureImpl
  :: forall a. JobPool -> AnyFutureMap -> Int -> (Unit -> Effect a) -> Effect AnyFuture

foreign import parMapEffectImpl :: forall a b. Int -> (a -> Effect b) -> Array a -> Effect (Array b)

completeJob :: forall a. JobPool -> a -> Effect Unit
completeJob = completeJobImpl

awaitJob :: forall a. JobPool -> Effect a
awaitJob = awaitJobImpl

spawnFuture :: forall a. JobPool -> (Unit -> Effect a) -> Effect (Future a)
spawnFuture pool task = Future <$> spawnFutureImpl pool task

resolvedFuture :: forall a. a -> Effect (Future a)
resolvedFuture val = Future <$> resolvedFutureImpl val

awaitFuture :: forall a. Future a -> Effect a
awaitFuture (Future f) = awaitFutureImpl f

newFutureMap :: forall a. Effect (FutureMap a)
newFutureMap = FutureMap <$> newFutureMapImpl

putFuture :: forall a. FutureMap a -> Int -> Future a -> Effect Unit
putFuture (FutureMap m) key (Future f) = putFutureImpl m key f

takeOrSpawnFuture
  :: forall a. JobPool -> FutureMap a -> Int -> (Unit -> Effect a) -> Effect (Future a)
takeOrSpawnFuture pool (FutureMap m) key task =
  Future <$> takeOrSpawnFutureImpl pool m key task

parMapEffect :: forall a b. Int -> (a -> Effect b) -> Array a -> Effect (Array b)
parMapEffect = parMapEffectImpl
