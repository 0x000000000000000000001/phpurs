-- | CoreFn declaration-reference extraction, PHP FFI target scanning, and
-- | codegen/stdlib policy tables for `Phpurs.Analysis.PurlogDemand`.
module Phpurs.Analysis.PurlogDemand.Facts
  ( intrinsicWholeOnReachMods
  , conditionalStdlibHelpers
  , extractModuleFacts
  , scanPhpFfiTargetMods
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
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
  , ReExport(..)
  )
import Purlog.Demand (DeclRef, ModuleFacts)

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
  , Tuple "Data.Foldable"
      [ "foldM", "foldl", "foldr", "foldMap", "foldableArray", "foldlArray", "foldrArray" ]
  , Tuple "Data.Traversable" [ "traverse", "sequence", "traverseArrayImpl", "traversableArray" ]
  ]

extractModuleFacts :: Module Ann -> ModuleFacts
extractModuleFacts (Module m) =
  let
    selfMod = unwrap m.name
    foreignNames = map unwrap (Array.fromFoldable (Map.keys m.foreign))
    foreignSet = Set.fromFoldable foreignNames
    baseRefs = foldl (addBind selfMod) Map.empty m.decls
    declRefs = foldl (addReExport foreignSet) baseRefs m.reExports
  in
    { name: selfMod
    , exports: map unwrap m.exports
    , foreignNames
    , declRefs
    }

addReExport
  :: Set String -> Map String (Array DeclRef) -> ReExport -> Map String (Array DeclRef)
addReExport foreignSet acc (ReExport (ModuleName reMod) (Ident reIdent)) =
  if Map.member reIdent acc || Set.member reIdent foreignSet then acc
  else Map.insert reIdent [ { mod: reMod, ident: reIdent } ] acc

addBind :: String -> Map String (Array DeclRef) -> Bind Ann -> Map String (Array DeclRef)
addBind selfMod acc = case _ of
  NonRec (Binding _ (Ident nm) expr) ->
    Map.insert nm (Array.fromFoldable (collectExprRefs selfMod Set.empty expr)) acc
  Rec bs ->
    foldl
      ( \m (Binding _ (Ident nm) expr) ->
          Map.insert nm (Array.fromFoldable (collectExprRefs selfMod Set.empty expr)) m
      )
      acc
      bs

collectExprRefs :: String -> Set String -> Expr Ann -> Set DeclRef
collectExprRefs selfMod = go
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
    ExprLet _ binds body -> collectLetRefs go loc binds body
    ExprCase _ scs alts -> collectCaseRefs selfMod go loc scs alts

collectLetRefs
  :: (Set String -> Expr Ann -> Set DeclRef)
  -> Set String
  -> Array (Bind Ann)
  -> Expr Ann
  -> Set DeclRef
collectLetRefs go loc binds body =
  let
    step st = case _ of
      NonRec (Binding _ (Ident nm) e) ->
        { loc: Set.insert nm st.loc, refs: Set.union st.refs (go st.loc e) }
      Rec bs ->
        let
          recLoc = foldl (\s (Binding _ (Ident nm) _) -> Set.insert nm s) st.loc bs
          recRefs = foldl (\a (Binding _ _ e) -> Set.union a (go recLoc e)) st.refs bs
        in
          { loc: recLoc, refs: recRefs }
    res = foldl step { loc, refs: Set.empty } binds
  in
    Set.union res.refs (go res.loc body)

collectCaseRefs
  :: String
  -> (Set String -> Expr Ann -> Set DeclRef)
  -> Set String
  -> Array (Expr Ann)
  -> Array (CaseAlternative Ann)
  -> Set DeclRef
collectCaseRefs selfMod go loc scs alts =
  let
    scRefs = foldl (\acc s -> Set.union acc (go loc s)) Set.empty scs
  in
    foldl
      ( \acc (CaseAlternative bs g) ->
          let
            bRes = foldl (collectBinder selfMod) { loc, refs: Set.empty } bs
            gRefs = case g of
              Unconditional e -> go bRes.loc e
              Guarded gs -> foldl
                (\a (Guard c e) -> Set.union a (Set.union (go bRes.loc c) (go bRes.loc e)))
                Set.empty
                gs
          in
            Set.unions [ acc, bRes.refs, gRefs ]
      )
      scRefs
      alts

collectBinder
  :: String
  -> { loc :: Set String, refs :: Set DeclRef }
  -> Binder Ann
  -> { loc :: Set String, refs :: Set DeclRef }
collectBinder selfMod st = case _ of
  BinderNull _ -> st
  BinderVar _ (Ident nm) -> st { loc = Set.insert nm st.loc }
  BinderNamed _ (Ident nm) b -> collectBinder selfMod (st { loc = Set.insert nm st.loc }) b
  BinderLit _ lit -> foldl (collectBinder selfMod) st lit
  BinderConstructor _ (Qualified mbTypeMod _) (Qualified mbCtorMod (Ident ctorId)) bs ->
    let
      targetMod = case mbCtorMod of
        Just (ModuleName mn) -> mn
        Nothing -> case mbTypeMod of
          Just (ModuleName mn) -> mn
          Nothing -> selfMod
      refs' = Set.insert { mod: targetMod, ident: ctorId } st.refs
    in
      foldl (collectBinder selfMod) (st { refs = refs' }) bs

isIdentChar :: Char -> Boolean
isIdentChar c =
  (c >= 'A' && c <= 'Z')
    || (c >= 'a' && c <= 'z')
    || (c >= '0' && c <= '9')
    || c == '_'

scanWordEnd :: String -> Int -> Int
scanWordEnd src pos = case SCU.charAt pos src of
  Just c | isIdentChar c -> scanWordEnd src (pos + 1)
  _ -> pos

-- | Scan a PHP FFI source for both backslash namespace references
-- | (`\Data\Maybe\...`) and underscore-mangled global/function references
-- | (`$GLOBALS["Z_Library_value"]`, `$Z_Library_value`, `Z_Library_fn`)
-- | matching known PureScript modules.
scanPhpFfiTargetMods :: Set String -> Map String String -> String -> Array String
scanPhpFfiTargetMods knownMods modByKey src =
  if String.null src then []
  else Array.fromFoldable
    (scanUnderscoreRefs modByKey src (scanBackslashRefs knownMods src Set.empty))

scanBackslashRefs :: Set String -> String -> Set String -> Set String
scanBackslashRefs knownMods src = go 0
  where
  len = SCU.length src
  go i acc
    | i >= len = acc
    | otherwise = case SCU.indexOf' (Pattern "\\") i src of
        Nothing -> acc
        Just bs ->
          let
            start = bs + 1
          in
            case SCU.charAt start src of
              Just c | c >= 'A' && c <= 'Z' ->
                let
                  Tuple end segs = readSegs start []
                in
                  go end (addBackslashPrefixes knownMods segs acc)
              _ -> go start acc

  readSegs pos segs =
    let
      segEnd = scanWordEnd src pos
    in
      if segEnd <= pos then Tuple pos segs
      else
        let
          segs' = Array.snoc segs (SCU.slice pos segEnd src)
        in
          case SCU.charAt segEnd src of
            Just '\\' -> readSegs (segEnd + 1) segs'
            _ -> Tuple segEnd segs'

addBackslashPrefixes :: Set String -> Array String -> Set String -> Set String
addBackslashPrefixes knownMods segs acc =
  let
    total = Array.length segs
  in
    if total < 2 then acc
    else go total 1 "" acc
  where
  go total k cur a
    | k >= total = a
    | otherwise = case Array.index segs (k - 1) of
        Nothing -> a
        Just seg ->
          let
            next = if cur == "" then seg else cur <> "." <> seg
            a' = if Set.member next knownMods then Set.insert next a else a
          in
            go total (k + 1) next a'

scanUnderscoreRefs :: Map String String -> String -> Set String -> Set String
scanUnderscoreRefs modByKey src = go 0
  where
  len = SCU.length src
  prevIsIdent idx =
    if idx <= 0 then false
    else case SCU.charAt (idx - 1) src of
      Just c -> isIdentChar c
      Nothing -> false

  go i acc
    | i >= len = acc
    | otherwise = case SCU.charAt i src of
        Just c | c >= 'A' && c <= 'Z' && not (prevIsIdent i) ->
          let
            end = scanWordEnd src i
            word = SCU.slice i end src
          in
            go end (addUnderscorePrefixes modByKey word acc)
        _ -> go (i + 1) acc

addUnderscorePrefixes :: Map String String -> String -> Set String -> Set String
addUnderscorePrefixes modByKey word acc =
  if not (String.contains (Pattern "_") word) then acc
  else go (SCU.length word) acc
  where
  go pos a = case SCU.lastIndexOf' (Pattern "_") (pos - 1) word of
    Nothing -> a
    Just uIdx | uIdx <= 0 -> a
    Just uIdx ->
      let
        pref = SCU.slice 0 uIdx word
        a' = case Map.lookup pref modByKey of
          Just modNm -> Set.insert modNm a
          Nothing -> a
      in
        go uIdx a'
