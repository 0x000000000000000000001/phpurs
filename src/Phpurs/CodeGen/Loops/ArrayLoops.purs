-- | Direct PHP loop lowering and deforestation for pure `Array` and `List`
-- | traversals (`arrayMap`, `mapWithIndexArray`, `arrayBind`, `foldlArray`,
-- | `foldrArray`, `foldM`, `traverseArrayImpl`, `unfoldrArrayImpl`, `eqArray`,
-- | `eqArrayImpl`, `filterImpl`, `zipWithImpl`, `unzip`, `mapMaybe`, `anyImpl`,
-- | `allImpl`, `sort`, `sortBy`, `sortWith`, `nub`, `nubBy`, `enumFromTo`,
-- | `Data.List` `map`/`filter`/`foldl`/`zipWith`) and `composeImpl` fusion.
module Phpurs.CodeGen.Loops.ArrayLoops
  ( translateArrayLoopCall
  ) where

import Prelude

import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate)
import Phpurs.CodeGen.Loops.ArrayLoops.Compose (lowerCompose2, lowerCompose3, tryFuseCompose)
import Phpurs.CodeGen.Loops.ArrayLoops.Eq (lowerEqArrayDict, lowerEqArrayImpl)
import Phpurs.CodeGen.Loops.ArrayLoops.Filter (lowerAnyAll, lowerFilter, lowerMapMaybe)
import Phpurs.CodeGen.Loops.ArrayLoops.Fold
  ( lowerFoldlArray
  , lowerFoldlArrayVar
  , lowerFoldrArray
  , lowerFoldrArrayVar
  )
import Phpurs.CodeGen.Loops.ArrayLoops.FoldM (lowerFoldMArray, matchFoldMKind)
import Phpurs.CodeGen.Loops.ArrayLoops.List
  ( isListFoldr
  , lowerEnumFromToIntArray
  , lowerEnumFromToIntList
  , lowerFromFoldableList
  , lowerListFilter
  , lowerListMap
  )
import Phpurs.CodeGen.Loops.ArrayLoops.ListFold (lowerListFoldl, lowerListZipWith)
import Phpurs.CodeGen.Loops.ArrayLoops.Map
  ( lowerArrayBind
  , lowerArrayMap
  , lowerArrayMapVar
  , lowerMapWithIndex
  , lowerMapWithIndexTuple
  )
import Phpurs.CodeGen.Loops.ArrayLoops.Nub
  ( lowerNub
  , matchCompareNubKind
  , matchOrdNubKind
  )
import Phpurs.CodeGen.Loops.ArrayLoops.Sort
  ( isOrderingToIntFn
  , lowerSortDirect
  , lowerSortWith
  , lowerSortWithSpec
  , matchCompareSortSpec
  , matchCompareSortWithSpec
  , matchOrdSortFlag
  )
import Phpurs.CodeGen.Loops.ArrayLoops.Support
  ( isTopLevelVar
  , isTupleCtor
  , split2
  , split3
  , split4
  , split5
  , split6
  )
import Phpurs.CodeGen.Loops.ArrayLoops.Traverse (lowerTraverseArray, matchTraverseKind)
import Phpurs.CodeGen.Loops.ArrayLoops.Unfold (isStandardUnfoldHelpers, lowerUnfoldrArray)
import Phpurs.CodeGen.Loops.ArrayLoops.Zip
  ( lowerUnzip
  , lowerZipTuple
  , lowerZipWith
  , lowerZipWithVar
  )
import Phpurs.CodeGen.Loops.Common
  ( applyExtraArgs
  , flattenAnyCall
  , isQualified
  , matchOneArgAbs
  , matchTwoArgAbs
  , peelTco
  )
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..))

-- | Attempt direct PHP loop lowering for a saturated `Array`, `List`, or
-- | `composeImpl` call, applying any trailing over-applied arguments.
translateArrayLoopCall
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
translateArrayLoopCall translate ctx nextId expr =
  let
    Tuple head args = flattenAnyCall expr
  in
    case peelTco head of
      Var (Qualified (Just (ModuleName modName)) (Ident name)) ->
        dispatchQualifiedCall translate ctx nextId expr modName name args
      Accessor dict (GetProp prop) ->
        dispatchAccessorCall translate ctx nextId dict prop args
      _ -> Nothing

withExtra
  :: Translate
  -> TranslationContext
  -> Array TcoExpr
  -> TranslationResult
  -> Maybe TranslationResult
withExtra translate ctx extra res = Just (applyExtraArgs translate ctx res extra)

dispatchQualifiedCall
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> String
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchQualifiedCall translate ctx nextId expr modName name args = case modName of
  "Data.Functor" -> dispatchMapCall translate ctx nextId modName name args
  "Data.FunctorWithIndex" -> dispatchMapCall translate ctx nextId modName name args
  "Data.Foldable" -> dispatchFoldableCall translate ctx nextId name args
  "Data.Traversable" -> dispatchTraversableCall translate ctx nextId name args
  "Data.Unfoldable" -> dispatchUnfoldableCall translate ctx nextId name args
  "Data.Eq" -> case name, split3 args of
    "eqArrayImpl", Just { a: eqFn, b: xs, c: ys, extra } ->
      withExtra translate ctx extra (lowerEqArrayImpl translate ctx nextId eqFn xs ys)
    _, _ -> Nothing
  "Data.Array" -> dispatchArrayCall translate ctx nextId name args
  "Data.Enum" -> dispatchEnumCall translate ctx nextId name args
  "Data.List.Types" -> dispatchListCall translate ctx nextId modName name args
  "Data.List" -> dispatchListCall translate ctx nextId modName name args
  "Control.Bind" -> case name, split2 args of
    "arrayBind", Just { a: xs, b: fn, extra } -> do
      abs1 <- matchOneArgAbs fn
      withExtra translate ctx extra (lowerArrayBind translate ctx nextId xs abs1)
    _, _ -> Nothing
  "Control.Semigroupoid" -> dispatchComposeCall translate ctx nextId expr name args
  _ -> Nothing

dispatchMapCall
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchMapCall translate ctx nextId modName name args = case modName, name of
  "Data.Functor", "arrayMap" -> case split2 args of
    Just { a: fn, b: xs, extra } -> case matchOneArgAbs fn of
      Just abs1 -> withExtra translate ctx extra (lowerArrayMap translate ctx nextId abs1 xs)
      Nothing | isTopLevelVar fn ->
        withExtra translate ctx extra (lowerArrayMapVar translate ctx nextId fn xs)
      _ -> Nothing
    Nothing -> Nothing
  "Data.FunctorWithIndex", "mapWithIndexArray" -> case split2 args of
    Just { a: fn, b: xs, extra } -> case matchTwoArgAbs fn of
      Just abs2 -> withExtra translate ctx extra (lowerMapWithIndex translate ctx nextId abs2 xs)
      Nothing | isTupleCtor fn ->
        withExtra translate ctx extra (lowerMapWithIndexTuple translate ctx nextId xs)
      _ -> Nothing
    Nothing -> Nothing
  _, _ -> Nothing

dispatchFoldableCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchFoldableCall translate ctx nextId name args = case name of
  "foldlArray" -> case split3 args of
    Just { a: fn, b: initArg, c: xs, extra } -> case matchTwoArgAbs fn of
      Just abs2 ->
        withExtra translate ctx extra (lowerFoldlArray translate ctx nextId abs2 initArg xs)
      Nothing | isTopLevelVar fn ->
        withExtra translate ctx extra (lowerFoldlArrayVar translate ctx nextId fn initArg xs)
      _ -> Nothing
    Nothing -> Nothing
  "foldrArray" -> case split3 args of
    Just { a: fn, b: initArg, c: xs, extra } -> case matchTwoArgAbs fn of
      Just abs2 ->
        withExtra translate ctx extra (lowerFoldrArray translate ctx nextId abs2 initArg xs)
      Nothing | isTopLevelVar fn ->
        withExtra translate ctx extra (lowerFoldrArrayVar translate ctx nextId fn initArg xs)
      _ -> Nothing
    Nothing -> Nothing
  "foldM" -> case split5 args of
    Just { a: dictFold, b: dictMonad, c: fn, d: initArg, e: xs, extra }
      | isQualified "Data.Foldable" "foldableArray" dictFold -> do
          mKind <- matchFoldMKind dictMonad
          withExtra translate ctx extra (lowerFoldMArray translate ctx nextId mKind fn initArg xs)
    _ -> Nothing
  "foldl" -> case split4 args of
    Just { a: dict, b: fn, c: initArg, d: xs, extra }
      | isQualified "Data.List.Types" "foldableList" dict -> do
          abs2 <- matchTwoArgAbs fn
          withExtra translate ctx extra (lowerListFoldl translate ctx nextId abs2 initArg xs)
    _ -> Nothing
  _ -> Nothing

dispatchTraversableCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchTraversableCall translate ctx nextId name args = case name of
  "traverseArrayImpl" -> case split5 args of
    Just { a: applyE, b: mapE, c: pureE, d: fn, e: xs, extra } -> do
      kind <- matchTraverseKind applyE mapE pureE
      withExtra translate ctx extra (lowerTraverseArray translate ctx nextId kind fn xs)
    Nothing -> Nothing
  _ -> Nothing

dispatchUnfoldableCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchUnfoldableCall translate ctx nextId name args = case name of
  "unfoldrArrayImpl" -> case split6 args of
    Just { a: isNoth, b: fromJ, c: fstE, d: sndE, e: fn, f: seed, extra }
      | isStandardUnfoldHelpers isNoth fromJ fstE sndE ->
          withExtra translate ctx extra (lowerUnfoldrArray translate ctx nextId fn seed)
    _ -> Nothing
  _ -> Nothing

dispatchArrayCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchArrayCall translate ctx nextId name args = case name of
  "filterImpl" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      withExtra translate ctx extra (lowerFilter translate ctx nextId abs1 xs)
    Nothing -> Nothing
  "zipWithImpl" -> case split3 args of
    Just { a: fn, b: xs, c: ys, extra } -> case matchTwoArgAbs fn of
      Just abs2 -> withExtra translate ctx extra (lowerZipWith translate ctx nextId abs2 xs ys)
      Nothing | isTupleCtor fn ->
        withExtra translate ctx extra (lowerZipTuple translate ctx nextId xs ys)
      Nothing | isTopLevelVar fn ->
        withExtra translate ctx extra (lowerZipWithVar translate ctx nextId fn xs ys)
      _ -> Nothing
    Nothing -> Nothing
  "unzip" -> case Array.uncons args of
    Just { head: xs, tail: extra } ->
      withExtra translate ctx extra (lowerUnzip translate ctx nextId xs)
    Nothing -> Nothing
  "mapMaybe" -> case split2 args of
    Just { a: fn, b: xs, extra } ->
      withExtra translate ctx extra (lowerMapMaybe translate ctx nextId fn xs)
    Nothing -> Nothing
  "fromFoldableImpl" -> case split2 args of
    Just { a: foldrFn, b: xs, extra } | isListFoldr foldrFn ->
      withExtra translate ctx extra (lowerFromFoldableList translate ctx nextId xs)
    _ -> Nothing
  "fromFoldable" -> case split2 args of
    Just { a: dict, b: xs, extra } | isQualified "Data.List.Types" "foldableList" dict ->
      withExtra translate ctx extra (lowerFromFoldableList translate ctx nextId xs)
    _ -> Nothing
  _ -> dispatchArrayScanOrOrder translate ctx nextId name args

dispatchArrayScanOrOrder
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchArrayScanOrOrder translate ctx nextId name args = case name of
  "anyImpl" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      withExtra translate ctx extra (lowerAnyAll translate ctx nextId true abs1 xs)
    Nothing -> Nothing
  "allImpl" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      withExtra translate ctx extra (lowerAnyAll translate ctx nextId false abs1 xs)
    Nothing -> Nothing
  "sort" -> case split2 args of
    Just { a: dictOrd, b: xs, extra } -> do
      flag <- matchOrdSortFlag dictOrd
      withExtra translate ctx extra (lowerSortDirect translate ctx nextId { fn: "\\sort", flag } xs)
    Nothing -> Nothing
  "sortBy" -> case split2 args of
    Just { a: cmpFn, b: xs, extra } ->
      lowerSortByArgs translate ctx nextId cmpFn xs extra
    Nothing -> Nothing
  "sortByImpl" -> case split3 args of
    Just { a: cmpFn, b: toIntFn, c: xs, extra } | isOrderingToIntFn toIntFn ->
      lowerSortByArgs translate ctx nextId cmpFn xs extra
    _ -> Nothing
  "sortWith" -> case split3 args of
    Just { a: dictOrd, b: keyFn, c: xs, extra } -> do
      sortFlag <- matchOrdSortFlag dictOrd
      withExtra translate ctx extra (lowerSortWith translate ctx nextId sortFlag keyFn xs)
    Nothing -> Nothing
  "nub" -> case split2 args of
    Just { a: dictOrd, b: xs, extra } -> do
      nubKind <- matchOrdNubKind dictOrd
      withExtra translate ctx extra (lowerNub translate ctx nextId nubKind xs)
    Nothing -> Nothing
  "nubBy" -> case split2 args of
    Just { a: cmpFn, b: xs, extra } -> do
      nubKind <- matchCompareNubKind cmpFn
      withExtra translate ctx extra (lowerNub translate ctx nextId nubKind xs)
    Nothing -> Nothing
  _ -> Nothing

lowerSortByArgs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
lowerSortByArgs translate ctx nextId cmpFn xs extra = case matchCompareSortSpec cmpFn of
  Just spec -> withExtra translate ctx extra (lowerSortDirect translate ctx nextId spec xs)
  Nothing -> do
    swSpec <- matchCompareSortWithSpec cmpFn
    withExtra translate ctx extra (lowerSortWithSpec translate ctx nextId swSpec xs)

dispatchEnumCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchEnumCall translate ctx nextId name args = case name of
  "enumFromTo" -> case split4 args of
    Just { a: dictEnum, b: dictUnfold, c: lo, d: hi, extra }
      | isQualified "Data.Enum" "enumInt" dictEnum ->
          if isQualified "Data.Unfoldable1" "unfoldable1Array" dictUnfold then
            withExtra translate ctx extra (lowerEnumFromToIntArray translate ctx nextId lo hi)
          else if isQualified "Data.List.Types" "unfoldable1List" dictUnfold then
            withExtra translate ctx extra (lowerEnumFromToIntList translate ctx nextId lo hi)
          else Nothing
    _ -> Nothing
  _ -> Nothing

dispatchListCall
  :: Translate
  -> TranslationContext
  -> Int
  -> String
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchListCall translate ctx nextId modName name args = case modName, name of
  "Data.List.Types", "listMap" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      withExtra translate ctx extra (lowerListMap translate ctx nextId abs1 xs)
    Nothing -> Nothing
  "Data.List", "filter" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      withExtra translate ctx extra (lowerListFilter translate ctx nextId abs1 xs)
    Nothing -> Nothing
  "Data.List", "zipWith" -> case split3 args of
    Just { a: fn, b: xs, c: ys, extra } -> do
      abs2 <- matchTwoArgAbs fn
      withExtra translate ctx extra (lowerListZipWith translate ctx nextId abs2 xs ys)
    Nothing -> Nothing
  _, _ -> Nothing

dispatchComposeCall
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchComposeCall translate ctx nextId expr name args = case name of
  "composeImpl" -> case split3 args of
    Just { a: f, b: g, c: x, extra } ->
      withExtra translate ctx extra (lowerCompose3 translate ctx nextId f g x)
    Nothing -> case split2 args of
      Just { a: f, b: g, extra: [] } ->
        case tryFuseCompose translate ctx nextId expr f g of
          Just fused -> Just fused
          Nothing -> Just (lowerCompose2 translate ctx nextId expr f g)
      _ -> Nothing
  _ -> Nothing

dispatchAccessorCall
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchAccessorCall translate ctx nextId dict prop args = case prop of
  "foldl" | isQualified "Data.List.Types" "foldableList" dict -> case split3 args of
    Just { a: fn, b: initArg, c: xs, extra } -> do
      abs2 <- matchTwoArgAbs fn
      withExtra translate ctx extra (lowerListFoldl translate ctx nextId abs2 initArg xs)
    Nothing -> Nothing
  "map" | isQualified "Data.List.Types" "functorList" dict -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      withExtra translate ctx extra (lowerListMap translate ctx nextId abs1 xs)
    Nothing -> Nothing
  "eq" -> case flattenAnyCall dict of
    Tuple head [ elemDict ] | isQualified "Data.Eq" "eqArray" head -> case split2 args of
      Just { a: xs, b: ys, extra } ->
        withExtra translate ctx extra (lowerEqArrayDict translate ctx nextId elemDict xs ys)
      Nothing -> Nothing
    _ -> Nothing
  _ -> Nothing
