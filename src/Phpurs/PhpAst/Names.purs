-- | Mangled PHP identifier names shared across lowering and printing.
module Phpurs.PhpAst.Names
  ( safeFuncName
  , safeName
  ) where

import Prelude

import Data.String (Pattern(..), Replacement(..), replaceAll)

foreign import safeNameImpl :: String -> String
foreign import safeFuncNameImpl :: String -> String

safeName :: String -> String
safeName = safeNameImpl
  <<< replaceAll (Pattern "'") (Replacement "__prime__")

safeFuncName :: String -> String
safeFuncName = safeFuncNameImpl
  <<< replaceAll (Pattern "'") (Replacement "__prime__")
