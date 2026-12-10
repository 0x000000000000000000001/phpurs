-- | Collision-free prefixes and naming helpers for TAST passes. PHP class and
-- | function names are case-insensitive, so collision checks compare lowercased
-- | spellings and normalize prefixes to lowercase.
module Phpurs.TastPass.Common.Names
  ( freshPrefixFor
  , isUpperStart
  , modPrefix
  ) where

import Prelude

import Data.Array as A
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident, ModuleName)

-- | Choose a lowercase prefix `<family><n>_` that does not collide (case-
-- | insensitively) with any binding, constructor, or foreign import in `mod`.
freshPrefixFor :: String -> BackendModule -> String
freshPrefixFor family mod = go 0
  where
  base = String.toLower family
  names =
    map (String.toLower <<< unwrap)
      (A.concatMap (map (\(Tuple k _) -> k) <<< _.bindings) mod.bindings)
      <> map String.toLower (A.concatMap (map _.name <<< _.constructors) mod.dataDecls)
      <> map (String.toLower <<< unwrap) (Set.toUnfoldable (Map.keys mod.foreign) :: Array Ident)
  go n =
    let
      prefix = base <> show n <> "_"
    in
      if A.any (String.contains (Pattern prefix)) names then go (n + 1) else prefix

-- | Flatten a dotted PureScript module name into a PHP symbol prefix ending
-- | with `_`.
modPrefix :: ModuleName -> String
modPrefix name = String.joinWith "_" (String.split (Pattern ".") (unwrap name)) <> "_"

-- | Whether a string starts with an ASCII uppercase letter (`A`..`Z`).
isUpperStart :: String -> Boolean
isUpperStart s = case SCU.charAt 0 s of
  Just c -> c >= 'A' && c <= 'Z'
  Nothing -> false
