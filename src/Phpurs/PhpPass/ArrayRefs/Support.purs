-- | Small PHP-AST helpers shared by ownership analysis and rebuild rewriting.
module Phpurs.PhpPass.ArrayRefs.Support
  ( callHead
  , exprChildren
  , fieldAccessor
  , fieldIndexOf
  , mentionsRawVar
  , usesVar
  , varsIn
  ) where

import Prelude

import Data.Array as Array
import Data.Int as Int
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (flattenCalls, stripRef)
import Phpurs.PhpAst.Names (safeName)
import Phpurs.PhpAst.Traversal (children)

-- | Ownership scans keep match arms before the fallback in their dependency
-- | enumeration. All other nodes use the shared traversal across every scope.
exprChildren :: PhpExpr -> Array PhpExpr
exprChildren = case _ of
  PhpMatch s cases d -> Array.cons s (Array.concatMap (\c -> [ c.val, c.body ]) cases <> [ d ])
  e -> children e

fieldAccessor :: String -> Int -> PhpExpr
fieldAccessor p i = PhpPropertyAccess (PhpVar p) ("value" <> show i)

-- | Collect all variable names referenced across all scopes (including LHS of
-- | assignments, unsets, catch bindings, and stripped closure captures).
varsIn :: PhpExpr -> Array String
varsIn e = case e of
  PhpVar v -> [ v ]
  PhpAssign name rhs -> Array.cons name (varsIn rhs)
  PhpUnset v -> [ v ]
  PhpTryCatch tryB errVar catchB ->
    Array.cons errVar (Array.concatMap varsIn tryB <> Array.concatMap varsIn catchB)
  PhpFunction captures _ _ _ -> map stripRef captures <> Array.concatMap varsIn (exprChildren e)
  PhpCompactFunction captures _ _ _ ->
    map stripRef captures <> Array.concatMap varsIn (exprChildren e)
  _ -> Array.concatMap varsIn (exprChildren e)

-- | True when any `PhpRaw` node inside `e` references `$name`.
mentionsRawVar :: String -> PhpExpr -> Boolean
mentionsRawVar name = go
  where
  needle = Pattern ("$" <> safeName name)
  rawNeedle = Pattern ("$" <> name)
  go = case _ of
    PhpRaw raw -> String.contains needle raw || String.contains rawNeedle raw
    other -> Array.any go (exprChildren other)

usesVar :: String -> PhpExpr -> Boolean
usesVar name e = Array.elem name (varsIn e) || mentionsRawVar name e

-- | Match a direct call or flattened curried call targeting a global function.
callHead :: PhpExpr -> Maybe { target :: String, args :: Array PhpExpr }
callHead = case _ of
  PhpDirectCall target args -> Just { target, args }
  PhpGlobalVar mbMod ident -> Just { target: modKey mbMod ident, args: [] }
  e@(PhpCall _ _) -> case flattenCalls e of
    Tuple (PhpGlobalVar mbMod ident) args -> Just { target: modKey mbMod ident, args }
    _ -> Nothing
  _ -> Nothing

modKey :: Maybe (Array String) -> String -> String
modKey mbMod ident = case mbMod of
  Just parts -> String.joinWith "_" parts <> "_" <> ident
  Nothing -> ident

fieldIndexOf :: String -> Maybe Int
fieldIndexOf f = case String.stripPrefix (Pattern "value") f of
  Just digits -> Int.fromString digits
  Nothing -> Nothing
