-- | Prove when a PHP return type or statement block always yields a
-- | non-callable value so the printer can omit runtime over-application checks.
module Phpurs.Printer.NonCallable
  ( allReturnsNonCallable
  , isNonCallablePhpType
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), nonCallableMarker)
import Phpurs.Printer.Support (nestedBlocks)

isScalarPhpType :: String -> Boolean
isScalarPhpType ty = ty == "int" || ty == "float" || ty == "string" || ty == "bool"

isNonCallablePhpType :: String -> Boolean
isNonCallablePhpType ty = isScalarPhpType ty || ty == nonCallableMarker

-- | True when every `return` statement in `stmts` provably yields a PHP value
-- | that is not callable (scalar, ADT instance, record, array, null). Used to
-- | omit runtime over-application checks on functions and closures.
allReturnsNonCallable :: Array String -> Array PhpExpr -> Boolean
allReturnsNonCallable paramNames stmts =
  let
    params = Set.fromFoldable paramNames
    assignEntries =
      Map.toUnfoldable (buildAssignMap (collectAssigns stmts))
        :: Array (Tuple String (Array PhpExpr))
    fixSafe cur =
      let
        next = stepSafeVars params assignEntries cur
      in
        if next == cur then cur else fixSafe next
    safeVars = fixSafe Set.empty
    rets = collectReturns stmts
  in
    not (Array.null rets) && Array.all (isNonCallableExpr safeVars) rets

collectInBlocks :: forall a. (PhpExpr -> Maybe a) -> Array PhpExpr -> Array a
collectInBlocks pick = go
  where
  go = Array.concatMap \stmt -> case pick stmt of
    Just hit -> [ hit ]
    Nothing -> Array.concatMap go (nestedBlocks stmt)

collectAssigns :: Array PhpExpr -> Array (Tuple String PhpExpr)
collectAssigns = collectInBlocks case _ of
  PhpAssign v rhs -> Just (Tuple v rhs)
  _ -> Nothing

collectReturns :: Array PhpExpr -> Array PhpExpr
collectReturns = collectInBlocks case _ of
  PhpReturn e -> Just e
  _ -> Nothing

buildAssignMap :: Array (Tuple String PhpExpr) -> Map String (Array PhpExpr)
buildAssignMap = foldl
  ( \acc (Tuple v rhs) ->
      case Map.lookup v acc of
        Just prev -> Map.insert v (Array.snoc prev rhs) acc
        Nothing -> Map.insert v [ rhs ] acc
  )
  Map.empty

isNonCallableExpr :: Set String -> PhpExpr -> Boolean
isNonCallableExpr knownSafe = case _ of
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpNew _ _ -> true
  PhpClone _ -> true
  PhpAssocArray _ -> true
  PhpArray _ -> true
  PhpBinOp _ _ _ -> true
  PhpUnaryOp _ _ -> true
  PhpInstanceOf _ _ -> true
  PhpTernary _ t f -> isNonCallableExpr knownSafe t && isNonCallableExpr knownSafe f
  PhpMatch _ arms def ->
    Array.all (\a -> isNonCallableExpr knownSafe a.body) arms
      && isNonCallableExpr knownSafe def
  PhpRaw s -> isJust (String.stripSuffix (Pattern "::$instance") s)
  PhpVar v -> Set.member v knownSafe
  _ -> false

stepSafeVars
  :: Set String
  -> Array (Tuple String (Array PhpExpr))
  -> Set String
  -> Set String
stepSafeVars params assignEntries cur = foldl
  ( \acc (Tuple v rhss) ->
      if Set.member v params || Set.member v acc then acc
      else if Array.all (isNonCallableExpr cur) rhss then Set.insert v acc
      else acc
  )
  cur
  assignEntries
