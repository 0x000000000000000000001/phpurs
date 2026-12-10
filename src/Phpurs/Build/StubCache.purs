-- | Compact binary sidecar cache of lightweight CoreFn module stubs so warm
-- | incremental builds avoid eager `mu` materialization on backend cache hits.
module Phpurs.Build.StubCache
  ( ModuleStub
  , loadStubs
  , saveStubs
  , extractStub
  , makePlaceholderModule
  ) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Mu.Api (ModuleManifestEntry)
import Phpurs.Build.CacheBin as Bin
import Phpurs.Build.CacheWire.ExprType
  ( openWireReader
  , readExprType
  , wireReaderAtEnd
  , writeExprType
  )
import Phpurs.Build.CacheWire.Primitives
  ( readArray
  , readBool
  , readMap
  , readMaybe
  , writeArray
  , writeBool
  , writeMap
  , writeMaybe
  )
import PureScript.Backend.Optimizer.CoreFn
  ( Ann(..)
  , Bind(..)
  , Binding(..)
  , Expr(..)
  , ExprType
  , Ident(..)
  , Import(..)
  , Module(..)
  , ModuleName(..)
  , Qualified(..)
  , emptySpan
  , importName
  )

type ModuleStub =
  { name :: String
  , digest :: String
  , exportsMain :: Boolean
  , imports :: Array String
  , foreign :: Map Ident (Maybe ExprType)
  , untypedPrivates :: Array String
  }

stubAnn :: Ann
stubAnn = Ann { span: emptySpan, meta: Nothing, type: Nothing, sourceUsage: Nothing }

extractStub :: String -> Module Ann -> ModuleStub
extractStub digest (Module m) =
  { name: unwrap m.name
  , digest
  , exportsMain: Array.elem (Ident "main") m.exports
  , imports: map (unwrap <<< importName) m.imports
  , foreign: m.foreign
  , untypedPrivates: computeUntypedPrivates m.exports m.decls
  }

computeUntypedPrivates :: Array Ident -> Array (Bind Ann) -> Array String
computeUntypedPrivates exports decls =
  let
    exported = Set.fromFoldable exports
    flat = Array.concatMap flatten decls
    privateUntyped = Set.fromFoldable (map bindingIdent (Array.filter isUntyped flat))
  in
    map unwrap (Array.fromFoldable (Set.difference privateUntyped exported))
  where
  flatten = case _ of
    NonRec b -> [ b ]
    Rec bs -> bs
  bindingIdent (Binding _ ident _) = ident
  isUntyped (Binding (Ann ann) _ expr) = ann.type == Nothing && exprUntyped expr

exprUntyped :: Expr Ann -> Boolean
exprUntyped = case _ of
  ExprVar (Ann ann) _ -> ann.type == Nothing
  ExprLit (Ann ann) _ -> ann.type == Nothing
  ExprAbs (Ann ann) _ _ -> ann.type == Nothing
  ExprApp (Ann ann) _ _ -> ann.type == Nothing
  ExprTypeApp (Ann ann) _ _ -> ann.type == Nothing
  ExprLet (Ann ann) _ _ -> ann.type == Nothing
  ExprCase (Ann ann) _ _ -> ann.type == Nothing
  ExprConstructor (Ann ann) _ _ _ -> ann.type == Nothing
  ExprAccessor (Ann ann) _ _ -> ann.type == Nothing
  ExprUpdate (Ann ann) _ _ -> ann.type == Nothing

makePlaceholderModule :: ModuleManifestEntry -> ModuleStub -> Module Ann
makePlaceholderModule entry stub =
  Module
    { name: ModuleName entry.name
    , path: entry.path
    , span: emptySpan { path = entry.path }
    , imports: map (\imp -> Import stubAnn (ModuleName imp)) stub.imports
    , exports: if stub.exportsMain then [ Ident "main" ] else []
    , reExports: []
    , decls: map mkPrivateDecl stub.untypedPrivates
    , foreign: stub.foreign
    , comments: []
    , dataDecls: []
    , classDecls: []
    }
  where
  mkPrivateDecl id_ =
    NonRec (Binding stubAnn (Ident id_) (ExprVar stubAnn (Qualified Nothing (Ident id_))))

loadStubs :: String -> Effect (Map String ModuleStub)
loadStubs filePath = do
  bytes <- Bin.readBinFile filePath
  openWireReader bytes >>= case _ of
    Nothing -> pure Map.empty
    Just wr -> do
      stubs <- readArray wr.r \_ -> do
        name <- Bin.readStr wr.r
        digest <- Bin.readStr wr.r
        exportsMain <- readBool wr.r
        imports <- readArray wr.r Bin.readStr
        foreignMap <- readMap wr.r (\r' -> Ident <$> Bin.readStr r')
          (\r' -> readMaybe r' (\_ -> readExprType wr))
        untypedPrivates <- readArray wr.r Bin.readStr
        pure { name, digest, exportsMain, imports, foreign: foreignMap, untypedPrivates }
      atEnd <- wireReaderAtEnd wr
      pure $
        if atEnd then Map.fromFoldable (map (\s -> Tuple s.name s) stubs)
        else Map.empty

saveStubs :: String -> Map String ModuleStub -> Effect Unit
saveStubs filePath stubs = do
  w <- Bin.newWriter
  let arr = Array.fromFoldable (Map.values stubs)
  writeArray w writeStub arr
  bytes <- Bin.finishWriter w
  void $ Bin.writeBinFileAtomic filePath bytes
  where
  writeStub w' s = do
    Bin.writeStr w' s.name
    Bin.writeStr w' s.digest
    writeBool w' s.exportsMain
    writeArray w' Bin.writeStr s.imports
    writeMap w' (\w2 (Ident id_) -> Bin.writeStr w2 id_) (\w2 -> writeMaybe w2 writeExprType)
      s.foreign
    writeArray w' Bin.writeStr s.untypedPrivates
