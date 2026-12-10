-- | Direct PHP loop lowering and deforestation for pure `Array` and `List`
-- | traversals (`arrayMap`, `mapWithIndexArray`, `foldlArray`, `foldrArray`,
-- | `filterImpl`, `zipWithImpl`, `unzip`, `mapMaybe`, `anyImpl`, `allImpl`,
-- | `sortWith`, `nub`, `foldM`, `enumFromTo`) and `composeImpl` fusion.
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
  ( lowerEnumFromToIntArray
  , lowerEnumFromToIntList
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
import Phpurs.CodeGen.Loops.ArrayLoops.SortNub
  ( lowerNub
  , lowerSortDirect
  , lowerSortWith
  , lowerSortWithSpec
  , matchCompareNubKind
  , matchCompareSortSpec
  , matchCompareSortWithSpec
  , matchOrdNubKind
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
        dispatchListAccessorCall translate ctx nextId dict prop args
      _ -> Nothing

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
      pure (applyExtraArgs translate ctx (lowerEqArrayImpl translate ctx nextId eqFn xs ys) extra)
    _, _ -> Nothing
  "Data.Array" -> dispatchArrayCall translate ctx nextId name args
  "Data.Enum" -> dispatchEnumCall translate ctx nextId name args
  "Data.List.Types" -> dispatchListCall translate ctx nextId modName name args
  "Data.List" -> dispatchListCall translate ctx nextId modName name args
  "Control.Bind" -> case name, split2 args of
    "arrayBind", Just { a: xs, b: fn, extra } ->
      map
        (\abs1 -> applyExtraArgs translate ctx (lowerArrayBind translate ctx nextId xs abs1) extra)
        (matchOneArgAbs fn)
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
      Just abs1 ->
        pure (applyExtraArgs translate ctx (lowerArrayMap translate ctx nextId abs1 xs) extra)
      Nothing | isTopLevelVar fn ->
        pure (applyExtraArgs translate ctx (lowerArrayMapVar translate ctx nextId fn xs) extra)
      _ -> Nothing
    Nothing -> Nothing
  "Data.FunctorWithIndex", "mapWithIndexArray" -> case split2 args of
    Just { a: fn, b: xs, extra } -> case matchTwoArgAbs fn of
      Just abs2 ->
        pure (applyExtraArgs translate ctx (lowerMapWithIndex translate ctx nextId abs2 xs) extra)
      Nothing | isTupleCtor fn ->
        pure (applyExtraArgs translate ctx (lowerMapWithIndexTuple translate ctx nextId xs) extra)
      _ -> Nothing
    Nothing -> Nothing
  _, _ -> Nothing

dispatchFoldableCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchFoldableCall translate ctx nextId name args = case name of
  "foldlArray" -> case split3 args of
    Just { a: fn, b: initArg, c: xs, extra } -> case matchTwoArgAbs fn of
      Just abs2 ->
        pure
          ( applyExtraArgs translate ctx (lowerFoldlArray translate ctx nextId abs2 initArg xs)
              extra
          )
      Nothing | isTopLevelVar fn ->
        pure
          ( applyExtraArgs translate ctx (lowerFoldlArrayVar translate ctx nextId fn initArg xs)
              extra
          )
      _ -> Nothing
    Nothing -> Nothing
  "foldrArray" -> case split3 args of
    Just { a: fn, b: initArg, c: xs, extra } -> case matchTwoArgAbs fn of
      Just abs2 ->
        pure
          ( applyExtraArgs translate ctx (lowerFoldrArray translate ctx nextId abs2 initArg xs)
              extra
          )
      Nothing | isTopLevelVar fn ->
        pure
          ( applyExtraArgs translate ctx (lowerFoldrArrayVar translate ctx nextId fn initArg xs)
              extra
          )
      _ -> Nothing
    Nothing -> Nothing
  "foldM" -> case split5 args of
    Just { a: dictFold, b: dictMonad, c: fn, d: initArg, e: xs, extra }
      | isQualified "Data.Foldable" "foldableArray" dictFold -> do
          mKind <- matchFoldMKind dictMonad
          let lowered = lowerFoldMArray translate ctx nextId mKind fn initArg xs
          pure (applyExtraArgs translate ctx lowered extra)
    _ -> Nothing
  "foldl" -> case split4 args of
    Just { a: dict, b: fn, c: initArg, d: xs, extra }
      | isQualified "Data.List.Types" "foldableList" dict -> do
          abs2 <- matchTwoArgAbs fn
          pure
            ( applyExtraArgs translate ctx (lowerListFoldl translate ctx nextId abs2 initArg xs)
                extra
            )
    _ -> Nothing
  _ -> Nothing

dispatchTraversableCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchTraversableCall translate ctx nextId name args = case name of
  "traverseArrayImpl" -> case split5 args of
    Just { a: applyE, b: mapE, c: pureE, d: fn, e: xs, extra } -> do
      kind <- matchTraverseKind applyE mapE pureE
      pure (applyExtraArgs translate ctx (lowerTraverseArray translate ctx nextId kind fn xs) extra)
    Nothing -> Nothing
  _ -> Nothing

dispatchUnfoldableCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchUnfoldableCall translate ctx nextId name args = case name of
  "unfoldrArrayImpl" -> case split6 args of
    Just { a: isNoth, b: fromJ, c: fstE, d: sndE, e: fn, f: seed, extra }
      | isStandardUnfoldHelpers isNoth fromJ fstE sndE ->
          pure (applyExtraArgs translate ctx (lowerUnfoldrArray translate ctx nextId fn seed) extra)
    _ -> Nothing
  _ -> Nothing

dispatchArrayCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchArrayCall translate ctx nextId name args = case name of
  "filterImpl" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      pure (applyExtraArgs translate ctx (lowerFilter translate ctx nextId abs1 xs) extra)
    Nothing -> Nothing
  "zipWithImpl" -> case split3 args of
    Just { a: fn, b: xs, c: ys, extra } -> case matchTwoArgAbs fn of
      Just abs2 ->
        pure (applyExtraArgs translate ctx (lowerZipWith translate ctx nextId abs2 xs ys) extra)
      Nothing | isTupleCtor fn ->
        pure (applyExtraArgs translate ctx (lowerZipTuple translate ctx nextId xs ys) extra)
      Nothing | isTopLevelVar fn ->
        pure (applyExtraArgs translate ctx (lowerZipWithVar translate ctx nextId fn xs ys) extra)
      _ -> Nothing
    Nothing -> Nothing
  "unzip" -> case Array.uncons args of
    Just { head: xs, tail: extra } ->
      pure (applyExtraArgs translate ctx (lowerUnzip translate ctx nextId xs) extra)
    Nothing -> Nothing
  "mapMaybe" -> case split2 args of
    Just { a: fn, b: xs, extra } ->
      pure (applyExtraArgs translate ctx (lowerMapMaybe translate ctx nextId fn xs) extra)
    Nothing -> Nothing
  _ -> dispatchArrayScanOrOrder translate ctx nextId name args

dispatchArrayScanOrOrder
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchArrayScanOrOrder translate ctx nextId name args = case name of
  "anyImpl" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      pure (applyExtraArgs translate ctx (lowerAnyAll translate ctx nextId true abs1 xs) extra)
    Nothing -> Nothing
  "allImpl" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      pure (applyExtraArgs translate ctx (lowerAnyAll translate ctx nextId false abs1 xs) extra)
    Nothing -> Nothing
  "sort" -> case split2 args of
    Just { a: dictOrd, b: xs, extra } -> do
      flag <- matchOrdSortFlag dictOrd
      pure
        ( applyExtraArgs translate ctx
            (lowerSortDirect translate ctx nextId { fn: "\\sort", flag } xs)
            extra
        )
    Nothing -> Nothing
  "sortBy" -> case split2 args of
    Just { a: cmpFn, b: xs, extra } -> case matchCompareSortSpec cmpFn of
      Just spec ->
        pure (applyExtraArgs translate ctx (lowerSortDirect translate ctx nextId spec xs) extra)
      Nothing -> case matchCompareSortWithSpec cmpFn of
        Just swSpec ->
          pure
            ( applyExtraArgs translate ctx (lowerSortWithSpec translate ctx nextId swSpec xs)
                extra
            )
        Nothing -> Nothing
    Nothing -> Nothing
  "sortWith" -> case split3 args of
    Just { a: dictOrd, b: keyFn, c: xs, extra } -> do
      sortFlag <- matchOrdSortFlag dictOrd
      pure
        (applyExtraArgs translate ctx (lowerSortWith translate ctx nextId sortFlag keyFn xs) extra)
    Nothing -> Nothing
  "nub" -> case split2 args of
    Just { a: dictOrd, b: xs, extra } -> do
      nubKind <- matchOrdNubKind dictOrd
      pure (applyExtraArgs translate ctx (lowerNub translate ctx nextId nubKind xs) extra)
    Nothing -> Nothing
  "nubBy" -> case split2 args of
    Just { a: cmpFn, b: xs, extra } -> do
      nubKind <- matchCompareNubKind cmpFn
      pure (applyExtraArgs translate ctx (lowerNub translate ctx nextId nubKind xs) extra)
    Nothing -> Nothing
  _ -> Nothing

dispatchEnumCall
  :: Translate -> TranslationContext -> Int -> String -> Array TcoExpr -> Maybe TranslationResult
dispatchEnumCall translate ctx nextId name args = case name of
  "enumFromTo" -> case split4 args of
    Just { a: dictEnum, b: dictUnfold, c: lo, d: hi, extra }
      | isQualified "Data.Enum" "enumInt" dictEnum ->
          if isQualified "Data.Unfoldable1" "unfoldable1Array" dictUnfold then
            pure
              ( applyExtraArgs translate ctx (lowerEnumFromToIntArray translate ctx nextId lo hi)
                  extra
              )
          else if isQualified "Data.List.Types" "unfoldable1List" dictUnfold then
            pure
              ( applyExtraArgs translate ctx (lowerEnumFromToIntList translate ctx nextId lo hi)
                  extra
              )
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
      pure (applyExtraArgs translate ctx (lowerListMap translate ctx nextId abs1 xs) extra)
    Nothing -> Nothing
  "Data.List", "filter" -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      pure (applyExtraArgs translate ctx (lowerListFilter translate ctx nextId abs1 xs) extra)
    Nothing -> Nothing
  "Data.List", "zipWith" -> case split3 args of
    Just { a: fn, b: xs, c: ys, extra } -> do
      abs2 <- matchTwoArgAbs fn
      pure (applyExtraArgs translate ctx (lowerListZipWith translate ctx nextId abs2 xs ys) extra)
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
      Just (applyExtraArgs translate ctx (lowerCompose3 translate ctx nextId f g x) extra)
    Nothing -> case split2 args of
      Just { a: f, b: g, extra: [] } ->
        case tryFuseCompose translate ctx nextId expr f g of
          Just fused -> Just fused
          Nothing -> Just (lowerCompose2 translate ctx nextId expr f g)
      _ -> Nothing
  _ -> Nothing

dispatchListAccessorCall
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> String
  -> Array TcoExpr
  -> Maybe TranslationResult
dispatchListAccessorCall translate ctx nextId dict prop args = case prop of
  "foldl" | isQualified "Data.List.Types" "foldableList" dict -> case split3 args of
    Just { a: fn, b: initArg, c: xs, extra } -> do
      abs2 <- matchTwoArgAbs fn
      pure
        (applyExtraArgs translate ctx (lowerListFoldl translate ctx nextId abs2 initArg xs) extra)
    Nothing -> Nothing
  "map" | isQualified "Data.List.Types" "functorList" dict -> case split2 args of
    Just { a: fn, b: xs, extra } -> do
      abs1 <- matchOneArgAbs fn
      pure (applyExtraArgs translate ctx (lowerListMap translate ctx nextId abs1 xs) extra)
    Nothing -> Nothing
  "eq" -> case flattenAnyCall dict of
    Tuple head [ elemDict ] | isQualified "Data.Eq" "eqArray" head -> case split2 args of
      Just { a: xs, b: ys, extra } ->
        pure
          ( applyExtraArgs translate ctx (lowerEqArrayDict translate ctx nextId elemDict xs ys)
              extra
          )
      Nothing -> Nothing
    _ -> Nothing
  _ -> Nothing
