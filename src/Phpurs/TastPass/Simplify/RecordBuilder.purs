-- | Compile-time folding of linear `Record.Builder` mutations over record
-- | literals (`copyRecord`, `unsafeInsert`, `unsafeDelete`, `unsafeRename`,
-- | `unsafeModify`) into single `LitRecord` allocations.
module Phpurs.TastPass.Simplify.RecordBuilder
  ( tryFoldRecordBuilderCall
  , tryForwardRecordBuilderLet
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (LetFrame, local, peel, rewrapLetFrames)
import Phpurs.TastPass.Common.Scope (countLevelCap, freeLevels, maxLevel)
import Phpurs.TastPass.Simplify.Support (flattenNeutralCall, isPureAllocOrAtom, isStrictAtomicPure)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))

-- | Fold a direct `Record.Builder.{copyRecord, unsafeInsert, unsafeDelete,
-- | unsafeRename, unsafeModify}` call applied to a `LitRecord` with literal
-- | string key(s) into a single `LitRecord` expression.
tryFoldRecordBuilderCall :: ModuleName -> NeutralExpr -> Maybe NeutralExpr
tryFoldRecordBuilderCall modName expr
  | modName == ModuleName "Record.Builder" = Nothing
  | otherwise =
      let
        Tuple head args = flattenNeutralCall expr
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Record.Builder")) (Ident name)), _ ->
            foldBuilderOp name args
          _, _ -> Nothing

foldBuilderOp :: String -> Array NeutralExpr -> Maybe NeutralExpr
foldBuilderOp name args = case name, args of
  "copyRecord", [ rec ] | Lit (LitRecord props) <- peel rec ->
    Just (NeutralExpr (Lit (LitRecord props)))
  "unsafeInsert", [ keyArg, valArg, rec ]
    | Lit (LitString k) <- peel keyArg
    , Lit (LitRecord props) <- peel rec
    , isPureAllocOrAtom valArg || A.all (\(Prop _ e) -> isPureAllocOrAtom e) props ->
        Just (NeutralExpr (Lit (LitRecord (upsertProp k valArg props))))
  "unsafeDelete", [ keyArg, rec ]
    | Lit (LitString k) <- peel keyArg
    , Lit (LitRecord props) <- peel rec
    , droppedPure k props ->
        Just (NeutralExpr (Lit (LitRecord (A.filter (\(Prop pk _) -> pk /= k) props))))
  "unsafeRename", [ k1Arg, k2Arg, rec ]
    | Lit (LitString k1) <- peel k1Arg
    , Lit (LitString k2) <- peel k2Arg
    , Lit (LitRecord props) <- peel rec
    , Just (Prop _ v1) <- A.find (\(Prop pk _) -> pk == k1) props
    , k1 == k2 || droppedPure k2 props ->
        let
          withoutK1 = A.filter (\(Prop pk _) -> pk /= k1) props
        in
          Just (NeutralExpr (Lit (LitRecord (upsertProp k2 v1 withoutK1))))
  "unsafeModify", [ keyArg, fnArg, rec ]
    | Lit (LitString k) <- peel keyArg
    , Lit (LitRecord props) <- peel rec
    , Just (Prop _ curV) <- A.find (\(Prop pk _) -> pk == k) props
    , A.all (\(Prop pk e) -> pk == k || isPureAllocOrAtom e) props
    , isPureAllocOrAtom fnArg || isPureAllocOrAtom curV ->
        let
          nextV = NeutralExpr (App fnArg (NEA.singleton curV))
        in
          Just (NeutralExpr (Lit (LitRecord (upsertProp k nextV props))))
  _, _ -> Nothing

upsertProp :: String -> NeutralExpr -> Array (Prop NeutralExpr) -> Array (Prop NeutralExpr)
upsertProp k val props =
  if A.any (\(Prop pk _) -> pk == k) props then
    map (\p@(Prop pk _) -> if pk == k then Prop k val else p) props
  else A.snoc props (Prop k val)

droppedPure :: String -> Array (Prop NeutralExpr) -> Boolean
droppedPure k props = case A.find (\(Prop pk _) -> pk == k) props of
  Nothing -> true
  Just (Prop _ v) -> isPureAllocOrAtom v

-- | Forward a single-use `Let`-bound `LitRecord` into an immediate strict-spine
-- | `Record.Builder` call (`copyRecord`, `unsafeInsert`, `unsafeDelete`,
-- | `unsafeRename`, `unsafeModify`), hoisting non-atomic field values into `Let`
-- | frames at the original binding site to preserve exact evaluation order.
tryForwardRecordBuilderLet
  :: ModuleName -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryForwardRecordBuilderLet modName lvl val body
  | modName == ModuleName "Record.Builder" = Nothing
  | Lit (LitRecord props) <- peel val
  , countLevelCap 2 lvl body == 1 =
      let
        startLvl = max (maxLevel val) (maxLevel body) + 1
        hoisted = hoistNonAtomicProps startLvl props
        atomicRec = NeutralExpr (Lit (LitRecord hoisted.props))
        recFvs = freeLevels atomicRec
      in
        map (rewrapLetFrames hoisted.frames)
          (rewriteStrictBuilderUse lvl recFvs atomicRec Set.empty body)
  | otherwise = Nothing

hoistNonAtomicProps
  :: Int
  -> Array (Prop NeutralExpr)
  -> { frames :: Array LetFrame, props :: Array (Prop NeutralExpr) }
hoistNonAtomicProps startLvl props =
  let
    res = foldl step { nextLvl: startLvl, frames: [], props: [] } props
  in
    { frames: res.frames, props: res.props }
  where
  step acc (Prop k v)
    | isStrictAtomicPure v = acc { props = A.snoc acc.props (Prop k v) }
    | otherwise =
        let
          fLvl = Level acc.nextLvl
        in
          { nextLvl: acc.nextLvl + 1
          , frames: A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
          , props: A.snoc acc.props (Prop k (NeutralExpr (Local Nothing fLvl)))
          }

-- | Replace the single use of `target` when it appears in the record-argument
-- | slot of a `Record.Builder` call reachable along strict `Let` frames without
-- | shadowing any free level of `atomicRec`.
rewriteStrictBuilderUse
  :: Level -> Set Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
rewriteStrictBuilderUse target recFvs atomicRec shadowed expr = case peel expr of
  Let ident l v b ->
    case rewriteStrictBuilderUse target recFvs atomicRec shadowed v of
      Just v' -> Just (NeutralExpr (Let ident l v' b))
      Nothing
        | l == target -> Nothing
        | otherwise ->
            let
              sh' = if Set.member l recFvs then Set.insert l shadowed else shadowed
            in
              map (\b' -> NeutralExpr (Let ident l v b'))
                (rewriteStrictBuilderUse target recFvs atomicRec sh' b)
  App _ _ -> rewriteBuilderCall target recFvs atomicRec shadowed expr
  UncurriedApp _ _ -> rewriteBuilderCall target recFvs atomicRec shadowed expr
  _ -> Nothing

rewriteBuilderCall
  :: Level -> Set Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
rewriteBuilderCall target recFvs atomicRec shadowed expr
  | not (Set.isEmpty shadowed) = Nothing
  | otherwise =
      let
        Tuple head args = flattenNeutralCall expr
      in
        case peel head, args of
          Var (Qualified (Just (ModuleName "Record.Builder")) (Ident name)), _ ->
            case name, args of
              "copyRecord", [ rec ] ->
                if local target rec then Just atomicRec
                else rewriteRec rec >>= \r' -> rebuildCall expr [ r' ]
              "unsafeInsert", [ kArg, vArg, rec ]
                | Lit (LitString _) <- peel kArg ->
                    rewriteRec rec >>= \r' -> rebuildCall expr [ kArg, vArg, r' ]
              "unsafeDelete", [ kArg, rec ]
                | Lit (LitString _) <- peel kArg ->
                    rewriteRec rec >>= \r' -> rebuildCall expr [ kArg, r' ]
              "unsafeRename", [ k1Arg, k2Arg, rec ]
                | Lit (LitString _) <- peel k1Arg
                , Lit (LitString _) <- peel k2Arg ->
                    rewriteRec rec >>= \r' -> rebuildCall expr [ k1Arg, k2Arg, r' ]
              "unsafeModify", [ kArg, fArg, rec ]
                | Lit (LitString _) <- peel kArg ->
                    rewriteRec rec >>= \r' -> rebuildCall expr [ kArg, fArg, r' ]
              _, _ -> Nothing
          _, _ -> Nothing
      where
      rewriteRec rec
        | local target rec = Just atomicRec
        | otherwise = rewriteStrictBuilderUse target recFvs atomicRec shadowed rec
      rebuildCall orig newArgs = case peel orig of
        UncurriedApp fn _ -> Just (NeutralExpr (UncurriedApp fn newArgs))
        App fn _ -> map (\ne -> NeutralExpr (App fn ne)) (NEA.fromArray newArgs)
        _ -> Nothing
