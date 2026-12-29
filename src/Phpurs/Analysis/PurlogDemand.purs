-- | Whole-program Release declaration reachability and export-demand pruning
-- | for `phpurs`, powered by the target-independent `Purlog.Demand` solver.
-- |
-- | Runs only in `--release` with an explicit `--main <Module>` (never in `--dev`).
module Phpurs.Analysis.PurlogDemand
  ( computePhpDemand
  , demandHashForModule
  , isModuleReachable
  , pruneModuleWithDemand
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.Build.CacheKey (fingerprintString)
import Phpurs.Hash (fingerprintBytes)
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import PureScript.Backend.Optimizer.CoreFn
  ( Ann
  , Bind(..)
  , Binder(..)
  , Binding(..)
  , CaseAlternative(..)
  , CaseGuard(..)
  , Expr(..)
  , Guard(..)
  , Ident(..)
  , Module(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  , importName
  )
import Purlog.Demand
  ( DeclRef
  , DemandResult
  , ModuleFacts
  , defaultPolicy
  , emptyDemand
  , solveDemand
  )

-- | Core stdlib/runtime modules whose helpers may be synthesized directly by
-- | `phpurs` codegen or PBO when the module itself becomes reachable.
intrinsicWholeOnReachMods :: Set String
intrinsicWholeOnReachMods = Set.fromFoldable
  [ "Control.Applicative"
  , "Control.Apply"
  , "Control.Bind"
  , "Control.Category"
  , "Control.Monad"
  , "Control.Monad.Rec.Class"
  , "Control.Monad.ST.Internal"
  , "Control.Monad.ST.Ref"
  , "Control.Semigroupoid"
  , "Data.Array"
  , "Data.Array.ST"
  , "Data.Boolean"
  , "Data.Bounded"
  , "Data.Char"
  , "Data.Either"
  , "Data.Eq"
  , "Data.EuclideanRing"
  , "Data.Function"
  , "Data.Functor"
  , "Data.HeytingAlgebra"
  , "Data.Int"
  , "Data.Int.Bits"
  , "Data.Lazy"
  , "Data.Maybe"
  , "Data.Number"
  , "Data.Ord"
  , "Data.Ordering"
  , "Data.Ring"
  , "Data.Semigroup"
  , "Data.Semiring"
  , "Data.String.CodeUnits"
  , "Data.String.Common"
  , "Data.Tuple"
  , "Data.Unit"
  , "Effect"
  , "Effect.Aff"
  , "Effect.Exception"
  , "Effect.Ref"
  , "Effect.Uncurried"
  , "Effect.Unsafe"
  , "Partial.Unsafe"
  , "Record.Unsafe"
  , "Record.Unsafe.Union"
  , "Unsafe.Coerce"
  ]

conditionalStdlibHelpers :: Map String (Array String)
conditionalStdlibHelpers = Map.fromFoldable
  [ Tuple "Data.Enum" [ "charToEnum", "fromEnum", "toEnum", "enumFromTo", "enumInt" ]
  , Tuple "Data.Foldable" [ "foldM", "foldl", "foldr", "foldMap", "foldableArray", "foldlArray", "foldrArray" ]
  , Tuple "Data.Traversable" [ "traverse", "sequence", "traverseArrayImpl", "traversableArray" ]
  ]

extractModuleFacts :: Module Ann -> ModuleFacts
extractModuleFacts (Module m) =
  let
    selfMod = unwrap m.name
    declRefs = foldl (addBind selfMod) Map.empty m.decls
    foreignNames = map unwrap (Array.fromFoldable (Map.keys m.foreign))
  in
    { name: selfMod
    , exports: map unwrap m.exports
    , foreignNames
    , declRefs
    }

addBind :: String -> Map String (Array DeclRef) -> Bind Ann -> Map String (Array DeclRef)
addBind selfMod acc = case _ of
  NonRec (Binding _ (Ident nm) expr) ->
    Map.insert nm (Array.fromFoldable (collectExprRefs selfMod Set.empty expr)) acc
  Rec bs ->
    foldl (\m (Binding _ (Ident nm) expr) ->
      Map.insert nm (Array.fromFoldable (collectExprRefs selfMod Set.empty expr)) m
    ) acc bs

collectExprRefs :: String -> Set String -> Expr Ann -> Set DeclRef
collectExprRefs selfMod locals = go locals
  where
  go loc = case _ of
    ExprVar _ (Qualified (Just (ModuleName mn)) (Ident id_)) ->
      Set.singleton { mod: mn, ident: id_ }
    ExprVar _ (Qualified Nothing (Ident id_)) ->
      if Set.member id_ loc then Set.empty
      else Set.singleton { mod: selfMod, ident: id_ }
    ExprLit _ lit ->
      foldl (\acc e -> Set.union acc (go loc e)) Set.empty lit
    ExprConstructor _ _ _ _ -> Set.empty
    ExprAccessor _ e _ -> go loc e
    ExprUpdate _ e ps ->
      foldl (\acc (Prop _ v) -> Set.union acc (go loc v)) (go loc e) ps
    ExprAbs _ (Ident p) body -> go (Set.insert p loc) body
    ExprTypeApp _ e _ -> go loc e
    ExprApp _ f x -> Set.union (go loc f) (go loc x)
    ExprLet _ binds body ->
      let
        bindLocs = foldl (\s b -> case b of
          NonRec (Binding _ (Ident nm) _) -> Set.insert nm s
          Rec bs -> foldl (\s2 (Binding _ (Ident nm) _) -> Set.insert nm s2) s bs
        ) loc binds
        bindRefs = foldl (\acc b -> case b of
          NonRec (Binding _ _ e) -> Set.union acc (go loc e)
          Rec bs -> foldl (\a2 (Binding _ _ e) -> Set.union a2 (go bindLocs e)) acc bs
        ) Set.empty binds
      in Set.union bindRefs (go bindLocs body)
    ExprCase _ scs alts ->
      let scRefs = foldl (\acc s -> Set.union acc (go loc s)) Set.empty scs
      in foldl (\acc (CaseAlternative bs g) ->
        let
          bRes = foldl collectBinder { loc, refs: Set.empty } bs
          gRefs = case g of
            Unconditional e -> go bRes.loc e
            Guarded gs -> foldl (\a (Guard c e) -> Set.union a (Set.union (go bRes.loc c) (go bRes.loc e))) Set.empty gs
        in Set.unions [ acc, bRes.refs, gRefs ]
      ) scRefs alts

  collectBinder st = case _ of
    BinderNull _ -> st
    BinderVar _ (Ident nm) -> st { loc = Set.insert nm st.loc }
    BinderNamed _ (Ident nm) b -> collectBinder (st { loc = Set.insert nm st.loc }) b
    BinderLit _ lit -> foldl collectBinder st lit
    BinderConstructor _ (Qualified mbMod _) (Qualified _ (Ident ctorId)) bs ->
      let
        refs' = case mbMod of
          Just (ModuleName mn) -> Set.insert { mod: mn, ident: ctorId } st.refs
          Nothing -> st.refs
      in foldl collectBinder (st { refs = refs' }) bs

-- | Scan a PHP FFI source for both backslash namespace references
-- | (`\Data\Maybe\...`) and underscore-mangled global/function references
-- | (`$GLOBALS["Z_Library_value"]`, `$Z_Library_value`, `Z_Library_fn`)
-- | matching known PureScript modules.
scanPhpFfiTargetMods :: Set String -> Map String String -> String -> Array String
scanPhpFfiTargetMods knownMods modByKey src =
  if String.null src then []
  else Array.fromFoldable (goUnderscore 0 (goBackslash 0 Set.empty))
  where
  len = SCU.length src
  isIdentChar c =
    (c >= 'A' && c <= 'Z')
      || (c >= 'a' && c <= 'z')
      || (c >= '0' && c <= '9')
      || c == '_'
  isUpper c = c >= 'A' && c <= 'Z'

  goBackslash i acc
    | i >= len = acc
    | otherwise = case SCU.indexOf' (Pattern "\\") i src of
        Nothing -> acc
        Just bs ->
          let start = bs + 1
          in case SCU.charAt start src of
            Just c | isUpper c ->
              let Tuple end segs = readSegs start []
                  acc' = addPrefixes segs acc
              in goBackslash end acc'
            _ -> goBackslash start acc

  -- Scan uppercase identifiers containing `_` (e.g. `Z_Library_value`, `Solo_value`)
  -- and match prefixes against `modByKey` (`"Z_Library" -> "Z.Library"`).
  goUnderscore i acc
    | i >= len = acc
    | otherwise = case SCU.charAt i src of
        Just c | isUpper c && not (prevIsIdent i) ->
          let end = scanWord i
              word = SCU.slice i end src
              acc' = addKeyPrefixes word acc
          in goUnderscore end acc'
        _ -> goUnderscore (i + 1) acc

  prevIsIdent idx =
    if idx <= 0 then false
    else case SCU.charAt (idx - 1) src of
      Just c -> isIdentChar c
      Nothing -> false

  addKeyPrefixes word acc =
    if not (String.contains (Pattern "_") word) then acc
    else goU (SCU.length word) acc
    where
    goU pos a = case SCU.lastIndexOf' (Pattern "_") (pos - 1) word of
      Nothing -> a
      Just uIdx | uIdx <= 0 -> a
      Just uIdx ->
        let pref = SCU.slice 0 uIdx word
            a' = case Map.lookup pref modByKey of
              Just modNm -> Set.insert modNm a
              Nothing -> a
        in goU uIdx a'

  readSegs pos segs =
    let segEnd = scanWord pos
    in if segEnd <= pos then Tuple pos segs
       else
         let seg = SCU.slice pos segEnd src
             segs' = Array.snoc segs seg
         in case SCU.charAt segEnd src of
           Just '\\' -> readSegs (segEnd + 1) segs'
           _ -> Tuple segEnd segs'

  scanWord pos = case SCU.charAt pos src of
    Just c | isIdentChar c -> scanWord (pos + 1)
    _ -> pos

  addPrefixes segs acc =
    -- Drop the final segment (class/function name) and test prefixes as module names.
    let total = Array.length segs
    in if total < 2 then acc
       else goPfx total 1 "" acc
    where
    goPfx total k cur a
      | k >= total = a
      | otherwise = case Array.index segs (k - 1) of
          Nothing -> a
          Just seg ->
            let next = if cur == "" then seg else cur <> "." <> seg
                a' = if Set.member next knownMods then Set.insert next a else a
            in goPfx total (k + 1) next a'

computePhpDemand
  :: Maybe String
  -> Array (Module Ann)
  -> Map ModuleName String
  -> DemandResult
computePhpDemand mbMain mods foreignSources = case mbMain of
  Nothing -> emptyDemand
  Just mainMod ->
    let
      facts = map extractModuleFacts mods
      knownMods = Set.fromFoldable (map _.name facts)
      modByKey = Map.fromFoldable (map (\f -> Tuple (String.replaceAll (Pattern ".") (Replacement "_") f.name) f.name) facts)
      ffiWholeMods = foldl (\acc (Tuple (ModuleName nm) src) ->
        if String.null src then acc else Set.insert nm acc
      ) Set.empty (Map.toUnfoldable foreignSources :: Array (Tuple ModuleName String))
      ffiTargets = Array.concatMap (\(Tuple (ModuleName nm) src) ->
        if String.null src then []
        else map (\toMod -> { fromMod: nm, toMod }) (scanPhpFfiTargetMods knownMods modByKey src)
      ) (Map.toUnfoldable foreignSources :: Array (Tuple ModuleName String))
      condHelpers = Array.concatMap (\f ->
        case Map.lookup f.name conditionalStdlibHelpers of
          Nothing -> []
          Just hs -> Array.mapMaybe (\h ->
            if Map.member h f.declRefs || Array.elem h f.foreignNames
            then Just { fromMod: f.name, target: { mod: f.name, ident: h } }
            else Nothing
          ) hs
      ) facts
      specHelpers =
        if Set.member "Test.Spec.Discovery" knownMods then
          Array.mapMaybe (\f ->
            if f.name /= "Test.Spec.Discovery" && Array.elem "spec" f.exports
            then Just { fromMod: "Test.Spec.Discovery", target: { mod: f.name, ident: "spec" } }
            else Nothing
          ) facts
        else []
      policy = (defaultPolicy mainMod)
        { wholeOnReachMods = Set.union intrinsicWholeOnReachMods ffiWholeMods
        , modWholeTargets = ffiTargets
        , modHelperRefs = condHelpers <> specHelpers
        }
    in
      solveDemand policy facts

demandHashForModule :: DemandResult -> String -> String
demandHashForModule demand modName =
  if not demand.enabled then "ALL"
  else if Set.member modName demand.wholeReachableMods then "WHOLE"
  else
    let
      live = Array.sort (Array.fromFoldable (fromMaybe Set.empty (Map.lookup modName demand.reachableDeclsByMod)))
      ext = Array.sort (Array.fromFoldable (fromMaybe Set.empty (Map.lookup modName demand.extDemandedByMod)))
    in
      if Array.null live && Array.null ext then "EMPTY"
      else fingerprintString (fingerprintBytes (Bytes.fromString (String.joinWith "," live <> "\x00" <> String.joinWith "," ext) UTF8))

isModuleNameReachable :: DemandResult -> String -> Boolean
isModuleNameReachable demand dotted =
  if not demand.enabled then true
  else Set.member dotted demand.wholeReachableMods || Map.member dotted demand.reachableDeclsByMod

isModuleReachable :: DemandResult -> Module Ann -> Boolean
isModuleReachable demand (Module m) = isModuleNameReachable demand (unwrap m.name)

isCtorExpr :: Expr Ann -> Boolean
isCtorExpr = case _ of
  ExprConstructor _ _ _ _ -> true
  ExprTypeApp _ inner _ -> isCtorExpr inner
  _ -> false

pruneModuleWithDemand :: DemandResult -> Module Ann -> Module Ann
pruneModuleWithDemand demand mod@(Module m) =
  if not demand.enabled then mod
  else
    let
      dotted = unwrap m.name
      prunedImports = Array.filter (\imp -> isModuleNameReachable demand (unwrap (importName imp))) m.imports
    in if Set.member dotted demand.wholeReachableMods then
         Module (m { imports = prunedImports })
       else
         let
           liveSet = fromMaybe Set.empty (Map.lookup dotted demand.reachableDeclsByMod)
           extSet = fromMaybe Set.empty (Map.lookup dotted demand.extDemandedByMod)
           ctorNames = foldl collectCtors Set.empty m.decls
           collectCtors acc = case _ of
             NonRec (Binding _ (Ident nm) e) -> if isCtorExpr e then Set.insert nm acc else acc
             Rec bs -> foldl (\a (Binding _ (Ident nm) e) -> if isCtorExpr e then Set.insert nm a else a) acc bs
           keepBinding (Binding _ (Ident nm) e) = Set.member nm liveSet || isCtorExpr e
           prunedDecls = Array.mapMaybe (\bind -> case bind of
             NonRec b -> if keepBinding b then Just (NonRec b) else Nothing
             Rec bs ->
               let kept = Array.filter keepBinding bs
               in if Array.null kept then Nothing else Just (Rec kept)
           ) m.decls
           prunedExports = Array.filter (\id_@(Ident nm) ->
             Set.member nm extSet || Map.member id_ m.foreign || Set.member nm ctorNames
           ) m.exports
         in
           Module (m { imports = prunedImports, decls = prunedDecls, exports = prunedExports })
