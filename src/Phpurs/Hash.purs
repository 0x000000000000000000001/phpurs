-- | Content-addressed SHA-256 fingerprints shared by caching and FFI proofs.
module Phpurs.Hash
  ( Fingerprint
  , fingerprintBytes
  , fingerprintString
  ) where

import Prelude

import Node.Buffer.Immutable (ImmutableBuffer)

newtype Fingerprint = Fingerprint String

derive newtype instance eqFingerprint :: Eq Fingerprint

foreign import fingerprintBytesImpl :: ImmutableBuffer -> String

-- | Hash the exact bytes supplied to the caller, without UTF-8 decoding or mtime.
fingerprintBytes :: ImmutableBuffer -> Fingerprint
fingerprintBytes = Fingerprint <<< fingerprintBytesImpl

fingerprintString :: Fingerprint -> String
fingerprintString (Fingerprint value) = value
