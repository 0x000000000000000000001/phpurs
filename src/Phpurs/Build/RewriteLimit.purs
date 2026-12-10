-- | Validate the effective per-binding optimizer iteration guard once, before
-- | loading inputs, then share it between the builder and persistent keys.
module Phpurs.Build.RewriteLimit (parseLimit) where

import Prelude

import Data.Argonaut.Core (fromString, stringify)
import Data.Array as Array
import Data.Char (toCharCode)
import Data.Either (Either(..))
import Data.Foldable (foldM)
import Data.Int as Int
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.CodeUnits as SCU
import Data.String.Pattern (Pattern(..))

flagName :: String
flagName = "--rewrite-limit"

defaultLimit :: Int
defaultLimit = 10000

maxLimit :: Number
maxLimit = 2147483647.0

-- | Arguments have already been split using the shared CLI's grouping rules.
-- | Matches the other PHPurs numeric option: decimal syntax, either spelling,
-- | and the first occurrence wins. PBO decrements a PureScript Int to zero.
parseLimit :: Array String -> Either String Int
parseLimit args = go 0
  where
  prefix = Pattern (flagName <> "=")
  go i = case Array.index args i of
    Nothing -> Right defaultLimit
    Just arg
      | arg == flagName -> case Array.index args (i + 1) of
          Nothing -> Left ("Missing value for " <> flagName)
          Just val -> parsePositiveInt val
      | otherwise -> case String.stripPrefix prefix arg of
          Just val -> parsePositiveInt val
          Nothing -> go (i + 1)

parsePositiveInt :: String -> Either String Int
parsePositiveInt raw = case parseDecimalBounded maxLimit raw >>= Int.fromNumber of
  Just n | n >= 1 -> Right n
  _ -> Left
    ( "Invalid value for " <> flagName <> ": " <> stringify (fromString raw)
        <> "; expected a positive decimal integer from 1 to 2147483647"
    )

parseDecimalBounded :: Number -> String -> Maybe Number
parseDecimalBounded maxVal s =
  let
    chars = SCU.toCharArray s
  in
    if Array.null chars then Nothing
    else foldM step 0.0 chars
  where
  zeroCode = toCharCode '0'
  step acc ch
    | ch >= '0' && ch <= '9' =
        let
          next = acc * 10.0 + Int.toNumber (toCharCode ch - zeroCode)
        in
          if next > maxVal then Nothing else Just next
    | otherwise = Nothing
