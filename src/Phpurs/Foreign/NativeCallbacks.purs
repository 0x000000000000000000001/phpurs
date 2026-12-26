-- | Evidence about native callback wrappers, separate from flattened type arity.
-- | Foreign evidence is tied to the exact captured PHP bytes used for emission.
module Phpurs.Foreign.NativeCallbacks (Callbacks, fromForeign) where

import Data.Array as Array
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Node.Buffer.Immutable as Bytes
import Node.Encoding (Encoding(..))
import Phpurs.Hash (fingerprintBytes, fingerprintString)
import PureScript.Backend.Optimizer.CoreFn (ExprType(..), Ident(..), ModuleName(..), Qualified(..))

-- | Qualified foreign exports proven to have a native two-argument wrapper,
-- | `Int` accumulator/return checks, and a closed arithmetic body with no
-- | callback, effect, or stack observation.
type Callbacks = Set (Qualified Ident)

binaryInt :: ExprType -> Boolean
binaryInt (Func [ Int, Int ] Int) = true
binaryInt (Func [ Int ] (Func [ Int ] Int)) = true
binaryInt _ = false

-- | Reviewed SHA-256 fingerprints of `phpurs-prelude/src/Data/Semiring.php`.
-- | Both `intAdd` and `intMul` are raw binary arithmetic functions, and
-- | `Phpurs.Foreign.Legacy` emits two-argument wrappers for these exact
-- | signatures. Multiple hashes cover the original source, its formatted
-- | equivalent, and updated library checkouts so compiler and library versions
-- | can upgrade independently. Any modified or overridden FFI source receives
-- | no callback contract.
semiringSources :: Array String
semiringSources =
  [ "e3a03820f8461b5485f4515d91b6c0f17d092013e8c7cccc2ee8e5448f39b706"
  , "d9c36f1aa00c084dce84ab3fd33c39a8d88e97e645d57786fc0abc0f737d01a3"
  , "23ba947c63dba63329697734c0ec05d02daf4399101358e228b783b6c0c91d43"
  , "c991ae0059398807cd03d2a662c5464d876973598b1803632b4fd78c1d09d0ea"
  ]

-- | Derive proven native binary-callback evidence from a module's captured PHP
-- | FFI source and foreign type bindings.
fromForeign :: ModuleName -> Map Ident (Maybe ExprType) -> String -> Callbacks
fromForeign mn@(ModuleName "Data.Semiring") bindings source
  | Array.elem (fingerprintString (fingerprintBytes (Bytes.fromString source UTF8))) semiringSources =
      let
        prove ident = case Map.lookup ident bindings of
          Just (Just ty) | binaryInt ty -> Just (Qualified (Just mn) ident)
          _ -> Nothing
      in
        Set.fromFoldable (Array.mapMaybe prove [ Ident "intAdd", Ident "intMul" ])
fromForeign _ _ _ = Set.empty
