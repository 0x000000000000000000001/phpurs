-- | Single-pass O(N) scanner for module references in emitted PHP code,
-- | matching namespace (`A\B\`), escaped-namespace (`A\\B\\`), and global
-- | (`A_B_`) patterns without quadratic per-module substring scans.
module Phpurs.Printer.ModuleScan
  ( ModuleScanIndex
  , buildModuleScanIndex
  , scanReferencedModules
  ) where

import Prelude

import Data.Array as Array
import Data.Char (toCharCode)
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))

-- | Raw string indexing operates on UTF-16 code units under JS and UTF-8 bytes
-- | under Go and Rust. All hosts agree on token boundaries because every PHP
-- | namespace/global delimiter and PureScript module segment is 7-bit ASCII,
-- | non-ASCII bytes/code-units never alias ASCII delimiters, and `rawSlice`
-- | only consumes offsets returned by `rawLen`/`rawIndexOfByte`/`rawCodeAt`.
foreign import rawLen :: String -> Int
foreign import rawCodeAt :: String -> Int -> Int
foreign import rawIndexOfByte :: String -> Int -> Int -> Int
foreign import rawSlice :: String -> Int -> Int -> String

type ModuleScanIndex =
  { byNs :: Map String String
  , byGlob :: Map String String
  , firstNsDepth :: Map String Int
  , firstGlobDepth :: Map String Int
  , firstNsCodes :: Set Int
  , firstGlobCodes :: Set Int
  }

emptyIndex :: ModuleScanIndex
emptyIndex =
  { byNs: Map.empty
  , byGlob: Map.empty
  , firstNsDepth: Map.empty
  , firstGlobDepth: Map.empty
  , firstNsCodes: Set.empty
  , firstGlobCodes: Set.empty
  }

bsCode :: Int
bsCode = toCharCode '\\'

usCode :: Int
usCode = toCharCode '_'

codeUpperA :: Int
codeUpperA = toCharCode 'A'

codeUpperZ :: Int
codeUpperZ = toCharCode 'Z'

codeLowerA :: Int
codeLowerA = toCharCode 'a'

codeLowerZ :: Int
codeLowerZ = toCharCode 'z'

codeDigit0 :: Int
codeDigit0 = toCharCode '0'

codeDigit9 :: Int
codeDigit9 = toCharCode '9'

-- | Precompute prefix lookup tables from dotted PureScript module names.
buildModuleScanIndex :: Array String -> ModuleScanIndex
buildModuleScanIndex = foldl addModule emptyIndex
  where
  addModule idx modName =
    let
      nsSegs = String.split (Pattern ".") modName
      nsKey = String.joinWith "\\" nsSegs
      globKey = String.joinWith "_" nsSegs
      globParts = String.split (Pattern "_") globKey
      nsFirst = Array.head nsSegs
      globFirst = Array.head globParts
    in
      { byNs: Map.insert nsKey modName idx.byNs
      , byGlob: Map.insert globKey modName idx.byGlob
      , firstNsDepth: insertDepth nsFirst (Array.length nsSegs) idx.firstNsDepth
      , firstGlobDepth: insertDepth globFirst (Array.length globParts) idx.firstGlobDepth
      , firstNsCodes: insertFirstCode nsFirst idx.firstNsCodes
      , firstGlobCodes: insertFirstCode globFirst idx.firstGlobCodes
      }

  insertDepth mbFirst depth m = case mbFirst of
    Just seg | seg /= "" -> Map.insertWith max seg depth m
    _ -> m

  insertFirstCode mbFirst s = case mbFirst >>= SCU.charAt 0 of
    Just c -> Set.insert (toCharCode c) s
    Nothing -> s

-- | Return all indexed dotted module names referenced in stripped PHP code.
scanReferencedModules :: ModuleScanIndex -> String -> Set String
scanReferencedModules index body =
  if rawLen body == 0 then Set.empty
  else scanUnderscoreDeps index body (scanBackslashDeps index body Set.empty)

isGlobPartCode :: Int -> Boolean
isGlobPartCode c =
  (c >= codeUpperA && c <= codeUpperZ)
    || (c >= codeLowerA && c <= codeLowerZ)
    || (c >= codeDigit0 && c <= codeDigit9)

isNsSegCode :: Int -> Boolean
isNsSegCode c = isGlobPartCode c || c == usCode

scanBack :: (Int -> Boolean) -> String -> Int -> Int
scanBack pred str idx =
  if idx <= 0 then 0
  else if pred (rawCodeAt str (idx - 1)) then scanBack pred str (idx - 1)
  else idx

scanForward :: (Int -> Boolean) -> String -> Int -> Int
scanForward pred str idx =
  if pred (rawCodeAt str idx) then scanForward pred str (idx + 1)
  else idx

insertIfFound :: String -> Map String String -> Set String -> Set String
insertIfFound key table acc = case Map.lookup key table of
  Just modName -> Set.insert modName acc
  Nothing -> acc

scanBackslashDeps :: ModuleScanIndex -> String -> Set String -> Set String
scanBackslashDeps index body = go 0
  where
  len = rawLen body
  go i acc
    | i >= len = acc
    | otherwise =
        let
          bs = rawIndexOfByte body bsCode i
        in
          if bs < 0 then acc
          else
            let
              isDouble = rawCodeAt body (bs + 1) == bsCode
              step = if isDouble then 2 else 1
              segStart = scanBack isNsSegCode body bs
            in
              if segStart == bs || not (Set.member (rawCodeAt body segStart) index.firstNsCodes) then
                go (bs + step) acc
              else
                let
                  seg0 = rawSlice body segStart bs
                  acc' = case Map.lookup seg0 index.firstNsDepth of
                    Nothing -> acc
                    Just maxDepth ->
                      let
                        acc1 = insertIfFound seg0 index.byNs acc
                      in
                        if maxDepth <= 1 then acc1
                        else walkNs index isDouble step maxDepth 2 seg0 (bs + step) body acc1
                in
                  go (bs + step) acc'

walkNs
  :: ModuleScanIndex
  -> Boolean
  -> Int
  -> Int
  -> Int
  -> String
  -> Int
  -> String
  -> Set String
  -> Set String
walkNs index isDouble step maxDepth depth key pos body acc
  | depth > maxDepth = acc
  | otherwise =
      let
        segEnd = scanForward isNsSegCode body pos
      in
        if segEnd <= pos then acc
        else
          let
            hasSep =
              if isDouble then
                rawCodeAt body segEnd == bsCode && rawCodeAt body (segEnd + 1) == bsCode
              else rawCodeAt body segEnd == bsCode
          in
            if not hasSep then acc
            else
              let
                nextKey = key <> "\\" <> rawSlice body pos segEnd
                acc' = insertIfFound nextKey index.byNs acc
              in
                walkNs index isDouble step maxDepth (depth + 1) nextKey (segEnd + step) body acc'

scanUnderscoreDeps :: ModuleScanIndex -> String -> Set String -> Set String
scanUnderscoreDeps index body = go 0
  where
  len = rawLen body
  go i acc
    | i >= len = acc
    | otherwise =
        let
          us = rawIndexOfByte body usCode i
        in
          if us < 0 then acc
          else
            let
              segStart = scanBack isGlobPartCode body us
            in
              if
                segStart == us || not (Set.member (rawCodeAt body segStart) index.firstGlobCodes) then
                go (us + 1) acc
              else
                let
                  seg0 = rawSlice body segStart us
                  acc' = case Map.lookup seg0 index.firstGlobDepth of
                    Nothing -> acc
                    Just maxDepth ->
                      let
                        acc1 = insertIfFound seg0 index.byGlob acc
                      in
                        if maxDepth <= 1 then acc1
                        else walkGlob index maxDepth 2 segStart (us + 1) body acc1
                in
                  go (us + 1) acc'

walkGlob
  :: ModuleScanIndex
  -> Int
  -> Int
  -> Int
  -> Int
  -> String
  -> Set String
  -> Set String
walkGlob index maxDepth depth rootStart pos body acc
  | depth > maxDepth = acc
  | otherwise =
      let
        segEnd = scanForward isGlobPartCode body pos
      in
        if segEnd <= pos || rawCodeAt body segEnd /= usCode then acc
        else
          let
            key = rawSlice body rootStart segEnd
            acc' = insertIfFound key index.byGlob acc
          in
            walkGlob index maxDepth (depth + 1) rootStart (segEnd + 1) body acc'
