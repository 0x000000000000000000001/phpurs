-- | Exact contracts for the PHP traversal bodies consumed by `ArrayCallbacks`.
-- | Evidence is derived from the same source and signature captures as FFI emission.
module Phpurs.Foreign.Traversals (Traversal(..), Traversals, fromForeign) where

import Prelude

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Phpurs.Hash (fingerprintBytes, fingerprintString)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName(..))

-- | Reviewed foreign array-traversal implementations that `ArrayCallbacks` may
-- | specialize into direct PHP loops.
data Traversal = FoldlArray | FilterImpl

derive instance eqTraversal :: Eq Traversal
derive instance ordTraversal :: Ord Traversal

type Traversals = Set Traversal

-- | Reviewed SHA-256 fingerprints of `phpurs-foldable-traversable/src/Data/Foldable.php`
-- | across the original source, its formatted equivalent, and updated library
-- | checkouts. Modified or overridden sources receive no traversal contract.
foldableSources :: Array String
foldableSources =
  [ "ea67972f7d24df92cc8eb6c316316c43ee133c114b41c39269b2ebe49f53e19f"
  , "319880b50aa8038935fdf14ade3d69ad8a273cfee3708c8d2c159c5e86656130"
  , "c10b678a6a78634662695f46c939a958e79b2633f942468ad82432ab245fb418"
  ]

-- | Reviewed SHA-256 fingerprints of `phpurs-arrays/src/Data/Array.php` across
-- | the original source, its formatted equivalent, and updated library checkouts.
-- | Modified or overridden sources receive no traversal contract.
arraySources :: Array String
arraySources =
  [ "0233eeb307fce0499fb051f835f21a09c78cdd1447522fbe2b8067e53e7efe64"
  , "fae37d9d4cc2fc9585ae4e7b5d8ef893c7978c24dd8d280424353f30cdd049b4"
  , "2c1ad1f34abe3951456bfe99919f65ca92f545ee745cbe760851c02d469fa556"
  , "9b84f900792d88bd1d07c1c099a476e9451fe7a3697cc625374d1b15f0fa40a7"
  , "cca517949daaf250b3821c639506ec3f8fa7451c196e0959cfdf45b6556b8e87"
  ]

-- | Count once, ascending numeric indices, `f(acc)` before `xs[i]`, no mutation,
-- | callback retention, or additional effects; the wrapper has three native args.
foldSignature :: ExprType -> Boolean
foldSignature
  ( ForAll vars
      ( Func
          [ Func [ TypeVar b, TypeVar a ] (TypeVar next), TypeVar initial, Array (TypeVar item) ]
          (TypeVar result)
      )
  ) =
  Array.length vars == 2
    && a /= b
    && Array.elem a vars
    && Array.elem b vars
    && next == b
    && initial == b
    && result == b
    && item == a
foldSignature _ = false

-- | Unary predicate once per value in `foreach` insertion order, dense
-- | append-only result, no mutation or retention. `Fn2` is exported as the raw
-- | uncurried FFI value.
filterSignature :: ExprType -> Boolean
filterSignature
  ( ForAll [ a ]
      ( ADT "Data.Function.Uncurried.Fn2" [ "Data", "Function", "Uncurried", "Fn2" ]
          [ Func [ TypeVar item ] Boolean, Array (TypeVar input), Array (TypeVar result) ]
      )
  ) =
  item == a && input == a && result == a
filterSignature _ = false

-- | Prove traversal contracts for a module from its captured PHP source and
-- | foreign type bindings.
fromForeign :: ModuleName -> Map Ident (Maybe ExprType) -> String -> Traversals
fromForeign mn bindings source = case contract of
  Just { ident, signature, hashes, traversal }
    | Array.elem (fingerprintString (fingerprintBytes (Bytes.fromString source UTF8))) hashes ->
        case Map.lookup (Ident ident) bindings of
          Just (Just ty) | signature ty -> Set.singleton traversal
          _ -> Set.empty
  _ -> Set.empty
  where
  contract = case mn of
    ModuleName "Data.Foldable" -> Just
      { ident: "foldlArray"
      , signature: foldSignature
      , traversal: FoldlArray
      , hashes: foldableSources
      }
    ModuleName "Data.Array" -> Just
      { ident: "filterImpl"
      , signature: filterSignature
      , traversal: FilterImpl
      , hashes: arraySources
      }
    _ -> Nothing
