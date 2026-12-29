-- | Sectioned binary wire codecs for native module-cache metadata, PHP output
-- | payloads, PBO implementations, and per-binding content hashes.
module Phpurs.Build.CacheWire
  ( ImplHash
  , EncodedImpls
  , ReadImpl
  , ReadDirective
  , ReadArity
  , CachedMeta
  , CachedPhp
  , encodeMeta
  , decodeMeta
  , encodePhp
  , decodePhp
  , encodeImpls
  , encodeAndHashImpls
  , decodeImpls
  , hashImplementations
  , emptyHeaderModule
  ) where

import Prelude

import Data.Array as Array
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Phpurs.Build.CacheBin
  ( BinBytes
  , BinReader
  , BinWriter
  , beginBindingHash
  , endBindingHash
  , failReader
  , finishWriter
  , newDualWriter
  , newHashWriter
  , newTypeHashCache
  , newWriter
  , readStr
  , readU8
  , readVarInt
  , sha256BinBytes
  , writeStr
  , writeU8
  , writeVarInt
  )
import Phpurs.Build.CacheWire.Analysis
  ( readAnalysis
  , readExternImpl
  , writeAnalysis
  , writeExternImpl
  )
import Phpurs.Build.CacheWire.ExprType (WireReader, openWireReader, wireReaderAtEnd)
import Phpurs.Build.CacheWire.Primitives
  ( readArray
  , readBool
  , readMap
  , readMaybe
  , readQualIdent
  , readSet
  , writeArray
  , writeBool
  , writeMap
  , writeMaybe
  , writeQualIdent
  , writeSet
  )
import PureScript.Backend.Optimizer.Convert (BackendImplementations, BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName, Qualified(..))
import PureScript.Backend.Optimizer.Semantics
  ( EvalRef(..)
  , InlineAccessor(..)
  , InlineDirective(..)
  , InlineDirectiveMap
  )
import PureScript.Backend.Optimizer.Syntax (Level(..))
import Purlog.Demand (DeclRef)

type ImplHash = { ident :: String, hash :: String }
type EncodedImpls = { bytes :: BinBytes, hashes :: Array ImplHash }
type ReadImpl = { owner :: String, ident :: String, expectedHash :: String }

type ReadDirective =
  { owner :: String
  , ident :: String
  , expected :: Maybe (Map InlineAccessor InlineDirective)
  }

type ReadArity = { owner :: String, key :: String, expected :: Maybe Int }

type CachedMeta =
  { moduleName :: String
  , hasModular :: Boolean
  , modularSha :: String
  , hasBundle :: Boolean
  , directives :: InlineDirectiveMap
  , arities :: Map String Int
  , implHashes :: Array ImplHash
  , readImpls :: Array ReadImpl
  , readDirectives :: Array ReadDirective
  , readArities :: Array ReadArity
  , postPboDeclRefs :: Map String (Array DeclRef)
  , postPboWhole :: Boolean
  , postPboLiveDecls :: Set String
  , postPboExtDecls :: Set String
  }

type CachedPhp = { modularPhp :: Maybe String, bundlePhp :: Maybe String }

emptyHeaderModule :: ModuleName -> InlineDirectiveMap -> BackendModule
emptyHeaderModule name directives =
  { name
  , comments: []
  , imports: Set.empty
  , dataTypes: Map.empty
  , bindings: []
  , exports: Set.empty
  , reExports: Set.empty
  , dataDecls: []
  , classDecls: []
  , foreign: Map.empty
  , implementations: Map.empty
  , directives
  }

writeEvalRef :: BinWriter -> EvalRef -> Effect Unit
writeEvalRef w = case _ of
  EvalExtern qi -> do
    writeU8 w 0
    writeQualIdent w qi
  EvalLocal mbId (Level lvl) -> do
    writeU8 w 1
    writeMaybe w (\w' (Ident s) -> writeStr w' s) mbId
    writeVarInt w lvl

readEvalRef :: BinReader -> Effect EvalRef
readEvalRef r = readU8 r >>= case _ of
  0 -> EvalExtern <$> readQualIdent r
  1 -> do
    mbId <- readMaybe r (\r' -> Ident <$> readStr r')
    lvl <- readVarInt r
    pure (EvalLocal mbId (Level lvl))
  _ -> do
    failReader r
    pure (EvalLocal Nothing (Level 0))

writeInlineAccessor :: BinWriter -> InlineAccessor -> Effect Unit
writeInlineAccessor w = case _ of
  InlineProp s -> do
    writeU8 w 0
    writeStr w s
  InlineSpineProp s -> do
    writeU8 w 1
    writeStr w s
  InlineRef -> writeU8 w 2

readInlineAccessor :: BinReader -> Effect InlineAccessor
readInlineAccessor r = readU8 r >>= case _ of
  0 -> InlineProp <$> readStr r
  1 -> InlineSpineProp <$> readStr r
  2 -> pure InlineRef
  _ -> do
    failReader r
    pure InlineRef

writeInlineDirective :: BinWriter -> InlineDirective -> Effect Unit
writeInlineDirective w = case _ of
  InlineDefault -> writeU8 w 0
  InlineNever -> writeU8 w 1
  InlineAlways -> writeU8 w 2
  InlineArity n -> do
    writeU8 w 3
    writeVarInt w n

readInlineDirective :: BinReader -> Effect InlineDirective
readInlineDirective r = readU8 r >>= case _ of
  0 -> pure InlineDefault
  1 -> pure InlineNever
  2 -> pure InlineAlways
  3 -> InlineArity <$> readVarInt r
  _ -> do
    failReader r
    pure InlineDefault

writeDirEntries :: BinWriter -> Map InlineAccessor InlineDirective -> Effect Unit
writeDirEntries w = writeMap w writeInlineAccessor writeInlineDirective

readDirEntries :: BinReader -> Effect (Map InlineAccessor InlineDirective)
readDirEntries r = readMap r readInlineAccessor readInlineDirective

runDecode :: forall a. BinBytes -> (WireReader -> Effect a) -> Effect (Maybe a)
runDecode bytes decode = openWireReader bytes >>= case _ of
  Nothing -> pure Nothing
  Just wr -> do
    val <- decode wr
    atEnd <- wireReaderAtEnd wr
    pure (if atEnd then Just val else Nothing)

encodeImpls :: BackendImplementations -> Effect BinBytes
encodeImpls impls = do
  w <- newWriter
  writeMap w writeQualIdent
    ( \w' (Tuple an ex) -> do
        writeAnalysis w' an
        writeExternImpl w' ex
    )
    impls
  finishWriter w

-- | Encode a module's implementations and compute each binding's independent
-- | canonical SHA-256 hash in a single AST traversal.
encodeAndHashImpls :: BackendImplementations -> Effect EncodedImpls
encodeAndHashImpls impls = do
  w <- newDualWriter
  let entries = Map.toUnfoldable impls :: Array _
  writeVarInt w (Array.length entries)
  hashes <- go w entries 0 Nil
  bytes <- finishWriter w
  pure { bytes, hashes }
  where
  go w entries i acc = case Array.index entries i of
    Nothing -> pure (Array.reverse (Array.fromFoldable acc))
    Just (Tuple qi@(Qualified _ (Ident ident)) (Tuple an ex)) -> do
      writeQualIdent w qi
      beginBindingHash w
      writeAnalysis w an
      writeExternImpl w ex
      hash <- endBindingHash w
      go w entries (i + 1) (Cons { ident, hash } acc)

decodeImpls :: BinBytes -> Effect (Maybe BackendImplementations)
decodeImpls bytes = runDecode bytes \wr ->
  readMap wr.r readQualIdent \r' -> do
    an <- readAnalysis r'
    ex <- readExternImpl wr
    pure (Tuple an ex)

hashImplementations :: BackendImplementations -> Effect (Array ImplHash)
hashImplementations impls = do
  typeCache <- newTypeHashCache
  let entries = Map.toUnfoldable impls :: Array _
  go typeCache entries 0 Nil
  where
  go typeCache entries i acc = case Array.index entries i of
    Nothing -> pure (Array.reverse (Array.fromFoldable acc))
    Just (Tuple (Qualified _ (Ident ident)) (Tuple an ex)) -> do
      w <- newHashWriter typeCache
      writeAnalysis w an
      writeExternImpl w ex
      bytes <- finishWriter w
      go typeCache entries (i + 1) (Cons { ident, hash: sha256BinBytes bytes } acc)

encodePhp :: CachedPhp -> Effect BinBytes
encodePhp php = do
  w <- newWriter
  writeMaybe w writeStr php.modularPhp
  writeMaybe w writeStr php.bundlePhp
  finishWriter w

decodePhp :: BinBytes -> Effect (Maybe CachedPhp)
decodePhp bytes = runDecode bytes \wr -> do
  modularPhp <- readMaybe wr.r readStr
  bundlePhp <- readMaybe wr.r readStr
  pure { modularPhp, bundlePhp }

encodeMeta :: CachedMeta -> Effect BinBytes
encodeMeta meta = do
  w <- newWriter
  writeStr w meta.moduleName
  writeBool w meta.hasModular
  writeStr w meta.modularSha
  writeBool w meta.hasBundle
  writeMap w writeEvalRef writeDirEntries meta.directives
  writeMap w writeStr writeVarInt meta.arities
  writeArray w
    ( \w' h -> do
        writeStr w' h.ident
        writeStr w' h.hash
    )
    meta.implHashes
  writeArray w
    ( \w' ri -> do
        writeStr w' ri.owner
        writeStr w' ri.ident
        writeStr w' ri.expectedHash
    )
    meta.readImpls
  writeArray w
    ( \w' rd -> do
        writeStr w' rd.owner
        writeStr w' rd.ident
        writeMaybe w' writeDirEntries rd.expected
    )
    meta.readDirectives
  writeArray w
    ( \w' ra -> do
        writeStr w' ra.owner
        writeStr w' ra.key
        writeMaybe w' writeVarInt ra.expected
    )
    meta.readArities
  writeMap w writeStr
    (\w' refs -> writeArray w' (\w2 ref -> writeStr w2 ref.mod *> writeStr w2 ref.ident) refs)
    meta.postPboDeclRefs
  writeBool w meta.postPboWhole
  writeSet w writeStr meta.postPboLiveDecls
  writeSet w writeStr meta.postPboExtDecls
  finishWriter w

decodeMeta :: BinBytes -> Effect (Maybe CachedMeta)
decodeMeta bytes = runDecode bytes \wr -> do
  let r = wr.r
  moduleName <- readStr r
  hasModular <- readBool r
  modularSha <- readStr r
  hasBundle <- readBool r
  directives <- readMap r readEvalRef readDirEntries
  arities <- readMap r readStr readVarInt
  implHashes <- readArray r \r' -> do
    ident <- readStr r'
    hash <- readStr r'
    pure { ident, hash }
  readImpls <- readArray r \r' -> do
    owner <- readStr r'
    ident <- readStr r'
    expectedHash <- readStr r'
    pure { owner, ident, expectedHash }
  readDirectives <- readArray r \r' -> do
    owner <- readStr r'
    ident <- readStr r'
    expected <- readMaybe r' readDirEntries
    pure { owner, ident, expected }
  readArities <- readArray r \r' -> do
    owner <- readStr r'
    key <- readStr r'
    expected <- readMaybe r' readVarInt
    pure { owner, key, expected }
  postPboDeclRefs <- readMap r readStr \r' ->
    readArray r' \r2 -> { mod: _, ident: _ } <$> readStr r2 <*> readStr r2
  postPboWhole <- readBool r
  postPboLiveDecls <- readSet r readStr
  postPboExtDecls <- readSet r readStr
  pure
    { moduleName
    , hasModular
    , modularSha
    , hasBundle
    , directives
    , arities
    , implHashes
    , readImpls
    , readDirectives
    , readArities
    , postPboDeclRefs
    , postPboWhole
    , postPboLiveDecls
    , postPboExtDecls
    }
