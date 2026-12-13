-- | Binary wire primitives, string interning, ExprType DAG table, sectioned
-- | cache I/O, and thread-safe runtime state for the native module cache.
module Phpurs.Build.CacheBin
  ( BinWriter
  , BinReader
  , BinBytes
  , TypeHashCache
  , CacheIndex
  , LiveState
  , ImplMemo
  , newWriter
  , newDualWriter
  , beginBindingHash
  , endBindingHash
  , newTypeHashCache
  , newHashWriter
  , writeU8
  , writeVarInt
  , writeF64
  , writeStr
  , writeTypeRef
  , finishWriter
  , lookupTypePtr
  , beginTypeNode
  , commitTypeNode
  , newReader
  , readerTypeCount
  , readerTypeStream
  , checkTypeStreamEnd
  , readU8
  , readVarInt
  , readF64
  , readStr
  , readerOk
  , readerAtEnd
  , failReader
  , binBytesOk
  , saveCacheFile
  , saveCacheFileIndexed
  , loadCacheMeta
  , loadCacheMetaIndexed
  , loadCachePhp
  , loadCacheImpl
  , removeCacheFile
  , readBinFile
  , writeBinFileAtomic
  , fileMatchesSha256
  , fileMatchesSha256Indexed
  , openCacheIndex
  , recordDiskStat
  , flushCacheIndex
  , sha256Utf8
  , sha256BinBytes
  , newLiveState
  , freezeLiveState
  , setOwnerImplHashes
  , lookupImplHash
  , setOwnerArities
  , checkOwnerArity
  , recordHit
  , wasHit
  , newImplMemo
  , getOrLoad
  ) where

import Prelude

import Effect (Effect)
import PureScript.Backend.Optimizer.CoreFn (ExprType)

foreign import data BinWriter :: Type
foreign import data BinReader :: Type
foreign import data BinBytes :: Type
foreign import data TypeHashCache :: Type
foreign import data CacheIndex :: Type
foreign import data LiveState :: Type
foreign import data ImplMemo :: Type

foreign import newWriter :: Effect BinWriter
foreign import newDualWriter :: Effect BinWriter
foreign import beginBindingHash :: BinWriter -> Effect Unit
foreign import endBindingHash :: BinWriter -> Effect String
foreign import newTypeHashCache :: Effect TypeHashCache
foreign import newHashWriter :: TypeHashCache -> Effect BinWriter
foreign import writeU8 :: BinWriter -> Int -> Effect Unit
foreign import writeVarInt :: BinWriter -> Int -> Effect Unit
foreign import writeF64 :: BinWriter -> Number -> Effect Unit
foreign import writeStr :: BinWriter -> String -> Effect Unit
foreign import writeTypeRef :: BinWriter -> Int -> Effect Unit
foreign import finishWriter :: BinWriter -> Effect BinBytes

foreign import lookupTypePtr :: BinWriter -> ExprType -> Effect Int
foreign import beginTypeNode :: BinWriter -> Effect BinWriter
foreign import commitTypeNode :: BinWriter -> ExprType -> Effect Int

foreign import newReader :: BinBytes -> Effect BinReader
foreign import readerTypeCount :: BinReader -> Effect Int
foreign import readerTypeStream :: BinReader -> Effect BinReader
foreign import checkTypeStreamEnd :: BinReader -> Effect Unit
foreign import readU8 :: BinReader -> Effect Int
foreign import readVarInt :: BinReader -> Effect Int
foreign import readF64 :: BinReader -> Effect Number
foreign import readStr :: BinReader -> Effect String
foreign import readerOk :: BinReader -> Effect Boolean
foreign import readerAtEnd :: BinReader -> Effect Boolean
foreign import failReader :: BinReader -> Effect Unit
foreign import binBytesOk :: BinBytes -> Boolean

foreign import saveCacheFile
  :: String -> String -> String -> BinBytes -> BinBytes -> BinBytes -> Effect Boolean

foreign import saveCacheFileIndexed
  :: CacheIndex -> String -> String -> String -> BinBytes -> BinBytes -> BinBytes -> Effect Boolean

foreign import loadCacheMeta :: String -> String -> String -> Effect BinBytes
foreign import loadCacheMetaIndexed :: CacheIndex -> String -> String -> String -> Effect BinBytes
foreign import loadCachePhp :: String -> String -> String -> Effect BinBytes
foreign import loadCacheImpl :: String -> String -> String -> Effect BinBytes
foreign import removeCacheFile :: String -> String -> Effect Unit
foreign import readBinFile :: String -> Effect BinBytes
foreign import writeBinFileAtomic :: String -> BinBytes -> Effect Boolean
foreign import fileMatchesSha256 :: String -> String -> Effect Boolean
foreign import fileMatchesSha256Indexed
  :: CacheIndex -> String -> String -> String -> Effect Boolean

foreign import openCacheIndex :: String -> String -> Effect CacheIndex
foreign import recordDiskStat :: CacheIndex -> String -> String -> String -> Effect Unit
foreign import flushCacheIndex
  :: CacheIndex -> String -> Array String -> Array String -> Effect Unit

foreign import sha256Utf8 :: String -> String
foreign import sha256BinBytes :: BinBytes -> String

foreign import newLiveState :: Effect LiveState
foreign import freezeLiveState :: LiveState -> Effect Unit
foreign import setOwnerImplHashes
  :: LiveState -> String -> Array String -> Array String -> Effect Unit

foreign import lookupImplHash :: LiveState -> String -> String -> Effect String
foreign import setOwnerArities :: LiveState -> String -> Array String -> Array Int -> Effect Unit
foreign import checkOwnerArity :: LiveState -> String -> String -> Boolean -> Int -> Effect Boolean
foreign import recordHit :: LiveState -> String -> Effect Unit
foreign import wasHit :: LiveState -> String -> Effect Boolean

foreign import newImplMemo :: Effect ImplMemo
foreign import getOrLoadImpl :: forall a. ImplMemo -> String -> (Unit -> Effect a) -> Effect a

getOrLoad :: forall a. ImplMemo -> String -> (Unit -> Effect a) -> Effect a
getOrLoad = getOrLoadImpl
