-- | Mangled PHP identifier names shared across lowering, FFI, and printing.
module Phpurs.PhpAst.Names
  ( safeFuncName
  , safeName
  ) where

foreign import safeName :: String -> String
foreign import safeFuncName :: String -> String
