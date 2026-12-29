-- | Persist freshly compiled modules into sectioned v2 native cache files,
-- | recording observed external implementation, directive and arity reads.
module Phpurs.Build.NativeCache.Store
  ( FreshSaveInput
  , NativeContext
  , SavedModule
  , planSelfKeys
  , storeFreshModules
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl)
import Data.List (List(..))
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust, maybe)
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect, foreachE)
import Phpurs.Build.CacheBin as Bin
import Phpurs.Build.CacheKey (ForeignInput(..), ModuleInput, Toolchain, fingerprintString)
import Phpurs.Build.CacheWire
  ( CachedMeta
  , EncodedImpls
  , ImplHash
  , encodeAndHashImpls
  , encodeMeta
  , encodePhp
  )
import Phpurs.Build.ModuleState (Emission, ModuleState, TranslatedModule)
import Phpurs.Build.Parallel as Parallel
import Phpurs.Foreign.NativeCallbacks (Callbacks)
import Phpurs.Foreign.Traversals (Traversal(..), Traversals)
import Phpurs.PhpAst (PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (flattenCalls)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.RuntimeNames as RuntimeNames
import PureScript.Backend.Optimizer.Convert (BackendImplementations)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Observation as Observation
import PureScript.Backend.Optimizer.Semantics (InlineDirectiveMap)

type NativeContext =
  { toolchain :: Toolchain
  , outputDir :: String
  , emission :: Emission
  , rewriteLimit :: Int
  , devMode :: Boolean
  , directivesHash :: String
  , baseDirectives :: InlineDirectiveMap
  , nativeCallbacks :: Callbacks
  , traversals :: Traversals
  }

planSelfKeys
  :: NativeContext
  -> Array ModuleInput
  -> Either String
       { orderedNames :: Array String
       , indexByName :: Map String Int
       , selfKeys :: Map String String
       }
planSelfKeys ctx modules = do
  names <- foldl addUnique (Right Map.empty) (Array.mapWithIndex Tuple modules)
  let contextKey = hashContext ctx
  selfKeys <- checkAndHash names contextKey 0 Map.empty
  let
    orderedNames = map _.name modules
  pure { orderedNames, indexByName: names, selfKeys }
  where
  n = Array.length modules
  addUnique acc (Tuple i m) = do
    seen <- acc
    if m.name == "" || Map.member m.name seen then
      Left ("Empty or duplicate cache module: " <> m.name)
    else Right (Map.insert m.name i seen)
  checkAndHash names contextKey i acc
    | i >= n = Right acc
    | otherwise = case Array.index modules i of
        Nothing -> Right acc
        Just m ->
          let
            ds = Set.toUnfoldable $ Set.delete m.name (Set.fromFoldable m.dependencies)
          in
            case Array.find (\d -> maybe false (_ >= i) (Map.lookup d names)) ds of
              Just bad -> Left ("Cache dependency " <> bad <> " must precede " <> m.name)
              Nothing ->
                checkAndHash names contextKey (i + 1)
                  (Map.insert m.name (hashSelfKey contextKey m ds) acc)

hashContext :: NativeContext -> String
hashContext ctx =
  let
    t = ctx.toolchain
    cbStr = String.joinWith "," $ map formatQual (Set.toUnfoldable ctx.nativeCallbacks :: Array _)
    trStr = String.joinWith "," $ map formatTrav (Set.toUnfoldable ctx.traversals :: Array _)
  in
    Bin.sha256Utf8 $ String.joinWith "\x00"
      [ "phpurs/native-cache-v3"
      , t.phpursVersion
      , t.pboVersion
      , fingerprintString t.backend
      , t.nodeVersion
      , t.v8Version
      , t.platform
      , t.arch
      , show ctx.rewriteLimit
      , show ctx.devMode
      , show ctx.emission.emitModules
      , show ctx.emission.emitBundle
      , ctx.directivesHash
      , cbStr
      , trStr
      ]
  where
  formatQual (Qualified mbM (Ident id_)) = fromMaybe "" (map unwrap mbM) <> "." <> id_
  formatTrav = case _ of
    FoldlArray -> "FoldlArray"
    FilterImpl -> "FilterImpl"

hashSelfKey :: String -> ModuleInput -> Array String -> String
hashSelfKey contextKey m deps =
  let
    ffiStr = case m.foreignInput of
      NoForeign -> "none"
      MissingForeign -> "missing"
      ForeignSource p content -> "source:" <> p <> ":" <> fingerprintString content
  in
    Bin.sha256Utf8 $ String.joinWith "\x00"
      [ contextKey, m.name, fingerprintString m.coreFn, ffiStr, String.joinWith "," deps ]

type FreshSaveInput =
  { name :: String
  , tr :: TranslatedModule
  , state :: ModuleState
  , modularSha :: String
  , encodedImpls :: Maybe EncodedImpls
  , reads :: Maybe Observation.Reads
  }

type SavedModule =
  { selfKey :: String
  , meta :: CachedMeta
  , impls :: BackendImplementations
  }

storeFreshModules
  :: Int
  -> Bin.CacheIndex
  -> String
  -> Map String String
  -> Bin.LiveState
  -> Boolean
  -> Array FreshSaveInput
  -> Effect { count :: Int, saved :: Array SavedModule }
storeFreshModules jobs index directory selfKeys live _alreadyHashed fresh = do
  let missingEncoded = Array.filter (\item -> not (isJust item.encodedImpls)) fresh
  encodedMap <-
    if Array.null missingEncoded then pure Map.empty
    else do
      pairs <- mapWork missingEncoded encodeOne
      foreachE pairs \(Tuple name enc) ->
        Bin.setOwnerImplHashes live name (map _.ident enc.hashes) (map _.hash enc.hashes)
      pure (Map.fromFoldable pairs)
  Bin.freezeLiveState live
  results <- mapWork fresh (saveOne encodedMap)
  let saved = Array.catMaybes results
  pure { count: Array.length saved, saved }
  where
  mapWork :: forall a b. Array a -> (a -> Effect b) -> Effect (Array b)
  mapWork xs f =
    if Array.length xs <= 1 then traverse f xs
    else Parallel.parMapEffect (min jobs (Array.length xs)) f xs
  encodeOne item = Tuple item.name <$> encodeAndHashImpls item.state.backend.implementations
  saveOne encodedMap item = case Map.lookup item.name selfKeys of
    Nothing -> pure Nothing
    Just selfKey -> do
      enc <- case item.encodedImpls of
        Just pre -> pure pre
        Nothing -> case Map.lookup item.name encodedMap of
          Just pre -> pure pre
          Nothing -> encodeAndHashImpls item.state.backend.implementations
      mbMeta <- buildCachedMeta live item enc.hashes
      case mbMeta of
        Nothing -> pure Nothing
        Just meta -> do
          metaBytes <- encodeMeta meta
          phpBytes <- encodePhp
            { modularPhp: item.state.modularPhp, bundlePhp: item.state.bundlePhp }
          ok <- Bin.saveCacheFileIndexed index directory selfKey item.name metaBytes phpBytes
            enc.bytes
          pure $
            if ok then Just { selfKey, meta, impls: item.state.backend.implementations }
            else Nothing

buildCachedMeta :: Bin.LiveState -> FreshSaveInput -> Array ImplHash -> Effect (Maybe CachedMeta)
buildCachedMeta live item implHashes = do
  mbReadImpls <- case item.reads of
    Nothing -> pure (Just [])
    Just reads -> collectReadImpls live reads.implementations
  pure $ map (mkMeta implHashes) mbReadImpls
  where
  modularSha =
    if item.modularSha /= "" then item.modularSha
    else maybe "" Bin.sha256Utf8 item.state.modularPhp
  mkMeta hashes readImpls =
    { moduleName: item.name
    , hasModular: isJust item.state.modularPhp
    , modularSha
    , hasBundle: isJust item.state.bundlePhp
    , directives: item.state.backend.directives
    , arities: item.state.arities
    , implHashes: hashes
    , readImpls
    , readDirectives: case item.reads of
        Nothing -> []
        Just reads -> Array.mapMaybe collectDir (Map.toUnfoldable reads.directives :: Array _)
    , readArities: map
        ( \ref ->
            { owner: ref.owner, key: ref.key, expected: Map.lookup ref.key item.tr.allArities }
        )
        (collectExternalArityRefs item.name item.tr.phpFile)
    , postPboDeclRefs: item.state.postPboDeclRefs
    , postPboWhole: item.state.postPboWhole
    , postPboLiveDecls: item.state.postPboLiveDecls
    , postPboExtDecls: item.state.postPboExtDecls
    }
  collectDir (Tuple (Qualified mbMod (Ident ident)) expected) =
    map (\(ModuleName owner) -> { owner, ident, expected }) mbMod

collectReadImpls
  :: Bin.LiveState
  -> Map (Qualified Ident) Boolean
  -> Effect (Maybe (Array { owner :: String, ident :: String, expectedHash :: String }))
collectReadImpls live readsMap =
  go (Map.toUnfoldable readsMap :: Array _) 0 Nil
  where
  go entries i acc = case Array.index entries i of
    Nothing -> pure (Just (Array.reverse (Array.fromFoldable acc)))
    Just (Tuple (Qualified mbMod (Ident ident)) found) -> case mbMod of
      Nothing -> go entries (i + 1) acc
      Just (ModuleName owner) ->
        if not found then
          go entries (i + 1) (Cons { owner, ident, expectedHash: "" } acc)
        else do
          h <- Bin.lookupImplHash live owner ident
          if h == "" then pure Nothing
          else go entries (i + 1) (Cons { owner, ident, expectedHash: h } acc)

-- | Direct zero-allocation walk collecting external `PhpGlobalVar` references
-- | whose arities affect `printPhpFile`.
collectExternalArityRefs :: String -> PhpFile -> Array { owner :: String, key :: String }
collectExternalArityRefs ownName file =
  let
    refs = foldl (\acc decl -> walkExpr ownName acc decl.expression) Map.empty file.decls
  in
    map (\(Tuple key owner) -> { owner, key }) (Map.toUnfoldable refs :: Array _)

walkExprs :: String -> Map String String -> Array PhpExpr -> Map String String
walkExprs ownName = foldl (walkExpr ownName)

walkExpr :: String -> Map String String -> PhpExpr -> Map String String
walkExpr ownName acc = case _ of
  PhpGlobalVar (Just parts) ident ->
    let
      owner = String.joinWith "." parts
    in
      if owner == ownName then acc
      else Map.insert (safeName (String.joinWith "_" parts <> "_" <> ident)) owner acc
  PhpFunction _ _ _ body -> walkExprs ownName acc body
  PhpCompactFunction _ _ _ body -> walkExprs ownName acc body
  PhpCompactLoop _ _ _ body -> walkExprs ownName acc body
  PhpNativeFunction _ _ _ body -> walkExprs ownName acc body
  PhpUncurriedFunction _ _ _ body -> walkExprs ownName acc body
  PhpPrivateFunction _ _ _ body -> walkExprs ownName acc body
  PhpGlobalAssign _ e -> walkExpr ownName acc e
  PhpDirectCall _ args -> walkExprs ownName acc args
  PhpCall fn args -> walkExprs ownName (walkExpr ownName acc fn) args
  PhpNamedCall name args ->
    walkExprs ownName (recordExecEffRef ownName acc name args) args
  PhpArray xs -> walkExprs ownName acc xs
  PhpAssocArray xs -> foldl (\a x -> walkExpr ownName a x.value) acc xs
  PhpPropertyAccess e _ -> walkExpr ownName acc e
  PhpRecordAccess e _ -> walkExpr ownName acc e
  PhpArrayIndex e idx -> walkExpr ownName (walkExpr ownName acc e) idx
  PhpAssign _ e -> walkExpr ownName acc e
  PhpAssignExpr a b -> walkExpr ownName (walkExpr ownName acc a) b
  PhpIf cond yes no -> walkExprs ownName (walkExprs ownName (walkExpr ownName acc cond) yes) no
  PhpMatch e cases def ->
    foldl (\a c -> walkExpr ownName (walkExpr ownName a c.val) c.body)
      (walkExpr ownName (walkExpr ownName acc e) def)
      cases
  PhpThrow e -> walkExpr ownName acc e
  PhpTernary c y n -> walkExpr ownName (walkExpr ownName (walkExpr ownName acc c) y) n
  PhpReturn e -> walkExpr ownName acc e
  PhpBinOp _ a b -> walkExpr ownName (walkExpr ownName acc a) b
  PhpUnaryOp _ e -> walkExpr ownName acc e
  PhpWhile c body -> walkExprs ownName (walkExpr ownName acc c) body
  PhpTryCatch t _ c -> walkExprs ownName (walkExprs ownName acc t) c
  PhpNew _ args -> walkExprs ownName acc args
  PhpClone e -> walkExpr ownName acc e
  PhpSwitch e cases fb ->
    let
      acc1 = foldl (\a c -> walkExprs ownName (walkExprs ownName a c.matchCases) c.stmts)
        (walkExpr ownName acc e)
        cases
    in
      case fb of
        Nothing -> acc1
        Just stmts -> walkExprs ownName acc1 stmts
  PhpInstanceOf e _ -> walkExpr ownName acc e
  _ -> acc

recordExecEffRef :: String -> Map String String -> String -> Array PhpExpr -> Map String String
recordExecEffRef ownName acc name args =
  case name == RuntimeNames.qualified RuntimeNames.executeEffect, args of
    true, [ inner ] -> case flattenCalls inner of
      Tuple (PhpGlobalVar (Just parts) ident) _ ->
        let
          owner = String.joinWith "." parts
        in
          if owner == ownName then acc
          else Map.insert (safeName (String.joinWith "_" parts <> "_" <> ident <> "__phpurs_eff"))
            owner
            acc
      _ -> acc
    _, _ -> acc
