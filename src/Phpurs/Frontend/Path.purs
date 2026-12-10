-- | Pure path normalization and order-preserving deduplication helpers.
module Phpurs.Frontend.Path
  ( cleanRelPath
  , dedupPreserve
  , isAbsPath
  , joinPath
  , trimTrailingSlash
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.List (List(..))
import Data.List as List
import Data.Set as Set
import Data.String.CodeUnits as SCU

-- | Check whether a POSIX path starts with `/`.
isAbsPath :: String -> Boolean
isAbsPath p = SCU.take 1 p == "/"

-- | Trim trailing `/` characters while preserving root `"/"` and empty strings.
trimTrailingSlash :: String -> String
trimTrailingSlash s =
  if SCU.length s > 1 && SCU.takeRight 1 s == "/" then
    trimTrailingSlash (SCU.dropRight 1 s)
  else
    s

-- | Join a directory prefix and relative path, collapsing empty or `"."` prefixes.
joinPath :: String -> String -> String
joinPath dir rel =
  let
    clean = trimTrailingSlash dir
  in
    if clean == "" || clean == "." then rel
    else if clean == "/" then "/" <> rel
    else clean <> "/" <> rel

-- | Resolve a relative path against a workspace directory, stripping leading `"./"`.
cleanRelPath :: String -> String -> String
cleanRelPath wsDir raw =
  let
    p0 = trimTrailingSlash raw
    p =
      if p0 == "./" || p0 == "." then ""
      else if SCU.take 2 p0 == "./" then SCU.drop 2 p0
      else p0
  in
    if isAbsPath p then p
    else if wsDir == "" || wsDir == "." then p
    else if p == "" then wsDir
    else wsDir <> "/" <> p

-- | Remove duplicate strings while preserving first-occurrence order in O(n log n).
dedupPreserve :: Array String -> Array String
dedupPreserve xs =
  Array.fromFoldable $ List.reverse
    ( foldl
        ( \acc x ->
            if Set.member x acc.seen then acc
            else { seen: Set.insert x acc.seen, rev: Cons x acc.rev }
        )
        { seen: Set.empty, rev: Nil }
        xs
    ).rev
