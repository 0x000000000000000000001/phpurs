-- | Pointer memoization, string interning, parsing and Unicode FFI for MuHost.
module Phpurs.Frontend.MuHost.Perf
  ( charFromCode
  , codePointsToString
  , escapeJsonString
  , escapeLine
  , isUnicodeLower
  , isUnicodeOp
  , isUnicodeUpper
  , joinInts
  , joinStrings
  , mkCodePointSource
  , newPtrMemo
  , newStrInterner
  , parseHexInt
  , parseNumber
  , splitLines
  , unescapeLine
  ) where

import Data.Maybe (Maybe(..))
import Mu.Api (CodePointSource, PtrMemo(..), StrInterner(..))

type NumberResult =
  { ok :: Boolean
  , value :: Number
  }

type IntResult =
  { ok :: Boolean
  , value :: Int
  }

foreign import data NativePtrMemo :: Type
foreign import data NativeStrInterner :: Type
foreign import data NativeCodePoints :: Type

foreign import newNativePtrMemo :: Int -> NativePtrMemo
foreign import nativePtrMemoApply :: forall a b. NativePtrMemo -> (a -> b) -> a -> b
foreign import newNativeStrInterner :: Int -> NativeStrInterner
foreign import nativeStrIntern :: NativeStrInterner -> String -> String
foreign import joinStrings :: String -> Array String -> String
foreign import joinInts :: String -> Array Int -> String
foreign import escapeJsonString :: String -> String
foreign import escapeLine :: String -> String
foreign import unescapeLine :: String -> String
foreign import splitLines :: String -> Array String
foreign import parseNumberImpl :: String -> NumberResult
foreign import parseHexIntImpl :: String -> IntResult
foreign import charFromCode :: Int -> Char
foreign import newNativeCodePoints :: String -> NativeCodePoints
foreign import nativeCodePointsArray :: NativeCodePoints -> Array Int
foreign import nativeCodePointsSlice :: NativeCodePoints -> Int -> Int -> String
foreign import codePointsToString :: Array Int -> String
foreign import isUnicodeLower :: Int -> Boolean
foreign import isUnicodeUpper :: Int -> Boolean
foreign import isUnicodeOp :: Int -> Boolean

parseNumber :: String -> Maybe Number
parseNumber s =
  let
    res = parseNumberImpl s
  in
    if res.ok then Just res.value else Nothing

parseHexInt :: String -> Maybe Int
parseHexInt s =
  let
    res = parseHexIntImpl s
  in
    if res.ok then Just res.value else Nothing

newPtrMemo :: Int -> PtrMemo
newPtrMemo capHint =
  let
    m = newNativePtrMemo capHint
  in
    PtrMemo (\f x -> nativePtrMemoApply m f x)

newStrInterner :: Int -> StrInterner
newStrInterner capHint =
  let
    m = newNativeStrInterner capHint
  in
    StrInterner (\s -> nativeStrIntern m s)

mkCodePointSource :: String -> CodePointSource
mkCodePointSource s =
  let
    ncp = newNativeCodePoints s
  in
    { cps: nativeCodePointsArray ncp
    , slice: \start end -> nativeCodePointsSlice ncp start end
    }
