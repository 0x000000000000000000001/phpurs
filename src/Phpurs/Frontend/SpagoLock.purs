-- | Decode spago.lock metadata and resolve transitive package dependencies.
module Phpurs.Frontend.SpagoLock
  ( LockFile
  , LockPkg
  , WsPkg
  , collectTransitiveDeps
  , decodeLockFile
  ) where

import Prelude

import Data.Argonaut.Core (Json)
import Data.Argonaut.Decode (JsonDecodeError(..), decodeJson, getField, getFieldOptional)
import Data.Argonaut.Decode.Error (printJsonDecodeError)
import Data.Argonaut.Parser (jsonParser)
import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl)
import Data.List (List(..))
import Data.List as List
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Traversable (traverse)
import Foreign.Object (Object)
import Foreign.Object as Object

type WsPkg =
  { path :: String
  , coreDeps :: Array String
  , testDeps :: Array String
  }

type LockPkg =
  { pkgType :: String
  , version :: Maybe String
  , rev :: Maybe String
  , path :: Maybe String
  , subdir :: Maybe String
  , dependencies :: Array String
  }

type LockFile =
  { workspacePackages :: Object WsPkg
  , packages :: Object LockPkg
  }

-- | Collect all transitive package dependencies reachable from seed package names.
collectTransitiveDeps :: Object WsPkg -> Object LockPkg -> Array String -> Set String
collectTransitiveDeps wsPkgs lockPkgs seeds = go Set.empty (List.fromFoldable seeds)
  where
  go :: Set String -> List String -> Set String
  go visited = case _ of
    Nil -> visited
    Cons name rest ->
      if Set.member name visited then go visited rest
      else
        let
          nextVisited = Set.insert name visited
          deps = case Object.lookup name wsPkgs of
            Just ws -> ws.coreDeps
            Nothing -> case Object.lookup name lockPkgs of
              Just lp -> lp.dependencies
              Nothing -> []
          nextQueue =
            foldl (\q d -> if Set.member d nextVisited then q else Cons d q) rest deps
        in
          go nextVisited nextQueue

-- | Parse a `spago.lock` JSON payload into workspace and dependency package tables.
decodeLockFile :: String -> Either String LockFile
decodeLockFile text = do
  json <- jsonParser text
  case decodeRoot json of
    Left err -> Left (printJsonDecodeError err)
    Right ok -> Right ok

decodeRoot :: Json -> Either JsonDecodeError LockFile
decodeRoot json = do
  rootObj <- decodeJson json :: _ (Object Json)
  wsObj <- getField rootObj "workspace" :: _ (Object Json)
  wsPkgsRaw <- getField wsObj "packages" :: _ (Object Json)
  wsPkgs <- traverse decodeWsPkg wsPkgsRaw
  pkgsRaw <- getField rootObj "packages" :: _ (Object Json)
  pkgs <- traverse decodeLockPkg pkgsRaw
  pure { workspacePackages: wsPkgs, packages: pkgs }

decodeWsPkg :: Json -> Either JsonDecodeError WsPkg
decodeWsPkg json = do
  obj <- decodeJson json :: _ (Object Json)
  path <- fromMaybe "./" <$> (getFieldOptional obj "path" :: _ (Maybe String))
  coreDeps <- decodeSectionDeps obj "core"
  testDeps <- decodeSectionDeps obj "test"
  pure { path, coreDeps, testDeps }

decodeSectionDeps :: Object Json -> String -> Either JsonDecodeError (Array String)
decodeSectionDeps obj key = do
  mbSection <- getFieldOptional obj key :: _ (Maybe (Object Json))
  case mbSection of
    Nothing -> pure []
    Just sec -> do
      bp <- fromMaybe [] <$> (getFieldOptional sec "build_plan" :: _ (Maybe (Array String)))
      mbRaw <- getFieldOptional sec "dependencies" :: _ (Maybe (Array Json))
      ds <- case mbRaw of
        Nothing -> pure []
        Just arr -> traverse decodeDepEntry arr
      pure (if Array.null bp then ds else bp)

-- | Spago 1.x writes package dependencies either as plain package names
-- | (`"aff"`) or as single-key range objects (`{ "aff": ">=7.0.0 <9.0.0" }`).
decodeDepEntry :: Json -> Either JsonDecodeError String
decodeDepEntry json = case (decodeJson json :: _ String) of
  Right name -> Right name
  Left _ -> case (decodeJson json :: _ (Object Json)) of
    Right obj -> case Array.head (Object.keys obj) of
      Just name -> Right name
      Nothing -> Left (TypeMismatch "String or single-key dependency object")
    Left err -> Left err

decodeLockPkg :: Json -> Either JsonDecodeError LockPkg
decodeLockPkg json = do
  obj <- decodeJson json :: _ (Object Json)
  pkgType <- getField obj "type" :: _ String
  version <- getFieldOptional obj "version" :: _ (Maybe String)
  rev <- getFieldOptional obj "rev" :: _ (Maybe String)
  path <- getFieldOptional obj "path" :: _ (Maybe String)
  subdir <- getFieldOptional obj "subdir" :: _ (Maybe String)
  mbRaw <- getFieldOptional obj "dependencies" :: _ (Maybe (Array Json))
  dependencies <- case mbRaw of
    Nothing -> pure []
    Just arr -> traverse decodeDepEntry arr
  pure { pkgType, version, rev, path, subdir, dependencies }
