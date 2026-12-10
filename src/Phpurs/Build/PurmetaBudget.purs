-- | Parse and scope PHPurs's optional PBO RAM-cache budget.
module Phpurs.Build.PurmetaBudget
  ( parseBudget
  , withBudget
  ) where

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
import Effect.Aff (Aff, bracket)
import Effect.Class (liftEffect)
import PureScript.Backend.Optimizer.Cache (setPurmetaCacheBudgetBytes, trimPurmetaCache)

flagName :: String
flagName = "--purmeta-cache-mib"

mibBytes :: Number
mibBytes = 1048576.0

maxSafeMiB :: Number
maxSafeMiB = 8589934591.0

-- | Arguments have already been split using the shared CLI's grouping rules.
-- | Like the shared CLI parser, the first occurrence wins. Both spellings use
-- | decimal, integral MiB, with an exact safe integer byte count passed to PBO.
parseBudget :: Array String -> Either String (Maybe Number)
parseBudget args = go 0
  where
  prefix = Pattern (flagName <> "=")
  go i = case Array.index args i of
    Nothing -> Right Nothing
    Just arg
      | arg == flagName -> case Array.index args (i + 1) of
          Nothing -> Left ("Missing value for " <> flagName)
          Just val -> Just <$> parseMiBBytes val
      | otherwise -> case String.stripPrefix prefix arg of
          Just val -> Just <$> parseMiBBytes val
          Nothing -> go (i + 1)

parseMiBBytes :: String -> Either String Number
parseMiBBytes raw = case parseDecimalBounded maxSafeMiB raw of
  Just mib -> Right (mib * mibBytes)
  Nothing -> Left
    ( "Invalid value for " <> flagName <> ": " <> stringify (fromString raw)
        <> "; expected a non-negative integer MiB budget with a safe integer byte count"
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

withBudget :: forall a. Maybe Number -> Aff a -> Aff a
withBudget Nothing action = action
withBudget (Just bytes) action = bracket
  (liftEffect $ setPurmetaCacheBudgetBytes bytes)
  ( \previous -> liftEffect do
      void $ setPurmetaCacheBudgetBytes previous
      -- The invocation has ended: release any excess retained under a larger
      -- override before returning to another caller in the same process.
      trimPurmetaCache
  )
  (\_ -> action)
