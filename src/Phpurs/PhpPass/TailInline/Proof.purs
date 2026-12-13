-- | Pure predicates and name scans used by tail inlining.
module Phpurs.PhpPass.TailInline.Proof
  ( capturedNameSet
  , countVarReads
  , leafNode
  , localNames
  , readNameSet
  , returnLabels
  , terminates
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (all, any, foldl, foldMap)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (stripRef)
import Phpurs.PhpAst.Traversal (foldlLocalChildren, localChildren)

returnLabels :: Array PhpExpr -> Map.Map String String
returnLabels xs =
  let
    here = Array.mapMaybe identity $ Array.zipWith pair xs (Array.drop 1 xs)
    pair (PhpLabel label) (PhpReturn (PhpVar name)) = Just (Tuple label name)
    pair _ _ = Nothing
    nested = foldl Map.union Map.empty $ map
      ( case _ of
          PhpIf _ t e -> Map.union (returnLabels t) (returnLabels e)
          PhpWhile _ b -> returnLabels b
          PhpTryCatch t _ c -> Map.union (returnLabels t) (returnLabels c)
          PhpSwitch _ cs d -> foldl Map.union (returnLabels (fromMaybe [] d))
            (map (returnLabels <<< _.stmts) cs)
          _ -> Map.empty
      )
      xs
  in
    Map.union (Map.fromFoldable here) nested

-- | Leaf bodies cannot recurse, invoke FFI/callbacks, loop or construct closures.
-- | Typed PHP parameters/returns are excluded separately in `TailInline`: bypassing
-- | their runtime coercions/checks would require additional proof at the call site.
leafNode :: PhpExpr -> Boolean
leafNode = case _ of
  PhpVar _ -> true
  PhpGlobalVar _ _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpArray _ -> true
  PhpAssocArray _ -> true
  PhpPropertyAccess _ _ -> true
  PhpRecordAccess _ _ -> true
  PhpArrayIndex _ _ -> true
  PhpAssign _ _ -> true
  PhpIf _ _ _ -> true
  PhpMatch _ _ _ -> true
  PhpThrow _ -> true
  PhpTernary _ _ _ -> true
  PhpReturn _ -> true
  PhpBinOp _ _ _ -> true
  PhpUnaryOp _ _ -> true
  PhpRaw s | String.contains (Pattern "::$instance") s -> true
  PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__" -> true
  PhpNull -> true
  PhpRaw "null" -> true
  PhpNew _ _ -> true
  PhpSwitch _ _ _ -> true
  PhpInstanceOf _ _ -> true
  _ -> false

-- | Include nested closures when choosing a fresh prefix, even though the pass
-- | never rewrites their bodies. A caller may keep one in a local before the call.
localNames :: PhpExpr -> Array String
localNames = case _ of
  PhpVar v -> [ v ]
  PhpAssign v e -> [ v ] <> localNames e
  PhpFunction caps args _ body -> map stripRef caps <> map _.name args <> foldMap localNames body
  PhpCompactFunction caps args _ body ->
    map stripRef caps <> map _.name args <> foldMap localNames body
  e -> foldMap localNames (localChildren e)

readNameSet :: Array PhpExpr -> Set String
readNameSet = foldl go Set.empty
  where
  go acc = case _ of
    PhpVar v -> Set.insert v acc
    PhpFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    PhpCompactFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    e -> foldlLocalChildren go acc e

countVarReads :: String -> PhpExpr -> Int
countVarReads target = go
  where
  go = case _ of
    PhpVar v -> if v == target then 1 else 0
    PhpFunction caps _ _ _ ->
      foldl (\n c -> if stripRef c == target then n + 1 else n) 0 caps
    PhpCompactFunction caps _ _ _ ->
      foldl (\n c -> if stripRef c == target then n + 1 else n) 0 caps
    e -> foldlLocalChildren (\n c -> n + go c) 0 e

-- | Eliminating an assignment must not hide it from an escaping closure.
-- | Direct closure `use (...)` lists already contain every enclosing variable
-- | needed by that closure or any closure nested inside it.
capturedNameSet :: Array PhpExpr -> Set String
capturedNameSet = foldl go Set.empty
  where
  go acc = case _ of
    PhpFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    PhpCompactFunction caps _ _ _ -> foldl (\s c -> Set.insert (stripRef c) s) acc caps
    e -> foldlLocalChildren go acc e

-- | An inlined leaf body must leave the caller just as the original call did
-- | (rejecting fallthrough bodies instead of relying on PHP's implicit `null`
-- | return). Differs from `PhpAst.Analysis.blockTerminates` by using `any`
-- | (early returns anywhere in the block), requiring exhaustive `PhpSwitch` with
-- | `Just default`, and rejecting `PhpGoto`/`PhpContinue` (leaf bodies never loop).
terminates :: Array PhpExpr -> Boolean
terminates = any case _ of
  PhpReturn _ -> true
  PhpThrow _ -> true
  PhpIf _ t e -> terminates t && terminates e
  PhpSwitch _ cs (Just d) -> all (terminates <<< _.stmts) cs && terminates d
  _ -> false
