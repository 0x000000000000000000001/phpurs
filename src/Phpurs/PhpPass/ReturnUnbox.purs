-- | General return-product unboxing for intra-module workers.
-- |
-- | Identifies module functions (`PhpPrivateFunction`, `PhpUncurriedFunction`,
-- | `PhpNativeFunction`) whose every return path constructs the same product
-- | class (`new Cls($e0, ..., $ek)` with `2 <= k+1 <= 4`), either directly, via
-- | a constant-field hoisted CAF, or by forwarding another function proven to
-- | return the same product.
-- |
-- | When at least one intra-module call site consumes the returned product
-- | strictly via `->value0 .. ->valueK` projections (never letting the object
-- | escape), this pass emits a `PhpPrivateFunction` sibling
-- | (`<name>__phpurs_unboxed(..., &$__phpurs_ro_1, ..., &$__phpurs_ro_k)`) that
-- | returns field 0 directly and writes fields `1..k` into `&` out-parameters,
-- | and rewrites every non-escaping intra-module call site (including recursive
-- | self-calls) to call the unboxed worker with zero heap allocation.
module Phpurs.PhpPass.ReturnUnbox (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpPass.ReturnUnbox.Analyze (computeProductSigs, extractFnInfo)
import Phpurs.PhpPass.ReturnUnbox.RewriteCalls (rewriteCallStmts, rewriteInExpr)
import Phpurs.PhpPass.ReturnUnbox.Support (FnInfo, ProductSig, UnboxTarget, unboxSuffix)
import Phpurs.PhpPass.ReturnUnbox.UnboxBody (buildUnboxedClone)
import Phpurs.Printer.Names (safeFuncName)

optimize :: PhpFile -> PhpFile
optimize file =
  if A.null file.namespace then file
  else
    let
      modPrefix = String.joinWith "_" file.namespace <> "_"
      nsPath = "\\" <> String.joinWith "\\" file.namespace <> "\\"
      existingIds = Set.fromFoldable (map _.identifier file.decls)
      fnList = A.mapMaybe (extractFnInfo modPrefix existingIds) file.decls
      localToId = Map.fromFoldable (map (\f -> Tuple f.localName f.declId) fnList)
      sigMap = computeProductSigs file.namespace localToId fnList
    in
      if Map.isEmpty sigMap then file
      else applyUnbox file nsPath localToId fnList sigMap

applyUnbox
  :: PhpFile
  -> String
  -> Map String String
  -> Array FnInfo
  -> Map String ProductSig
  -> PhpFile
applyUnbox file nsPath localToId fnList sigMap =
  let
    targets = buildTargets nsPath fnList sigMap
    -- Build candidate unboxed clones (with internal call sites rewritten too).
    candidateClones = A.mapMaybe (buildUnboxedClone file.namespace localToId targets) fnList
    -- Rewrite non-escaping call sites across all original declarations.
    rewrittenOrig = map (rewriteDeclCalls file.namespace localToId targets) file.decls
    -- Only keep unboxed clones that are actually called by at least one
    -- rewritten original decl or reachable from one (fixed-point reachability).
    directUsed = foldl (\acc r -> Set.union acc r.used) Set.empty rewrittenOrig
    cloneUsedMap = Map.fromFoldable (map (\c -> Tuple c.declId c.used) candidateClones)
    reachable = closeReachable cloneUsedMap directUsed
    keptClones = A.mapMaybe
      (\c -> if Set.member c.declId reachable then Just c.decl else Nothing)
      candidateClones
  in
    if A.null keptClones then file
    else file { decls = keptClones <> map _.decl rewrittenOrig }

buildTargets :: String -> Array FnInfo -> Map String ProductSig -> Map String UnboxTarget
buildTargets nsPath fnList sigMap = Map.fromFoldable (A.mapMaybe buildOne fnList)
  where
  buildOne fn = case Map.lookup fn.declId sigMap of
    Nothing -> Nothing
    Just sig ->
      let
        unboxedFuncName = fn.funcName <> unboxSuffix
      in
        Just
          ( Tuple fn.declId
              { declId: fn.declId
              , localName: fn.localName
              , funcName: fn.funcName
              , unboxedPhpName: nsPath <> safeFuncName unboxedFuncName
              , arity: A.length fn.args
              , sig
              }
          )

closeReachable :: Map String (Set String) -> Set String -> Set String
closeReachable edges = go
  where
  go acc =
    let
      next = foldl
        ( \s id -> case Map.lookup id edges of
            Just deps -> Set.union s deps
            Nothing -> s
        )
        acc
        (Set.toUnfoldable acc :: Array String)
    in
      if Set.size next == Set.size acc then acc else go next

-- | Rewrite non-escaping call sites inside an original declaration (including
-- | nested closures inside top-level `PhpGlobalAssign` thunks!).
rewriteDeclCalls
  :: Array String
  -> Map String String
  -> Map String UnboxTarget
  -> PhpDecl
  -> { decl :: PhpDecl, used :: Set String }
rewriteDeclCalls ns localToId targets decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpNativeFunction name args ret r.stmts }, used: r.used }
  PhpUncurriedFunction name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpUncurriedFunction name args ret r.stmts }, used: r.used }
  PhpPrivateFunction name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpPrivateFunction name args ret r.stmts }, used: r.used }
  PhpCompactLoop name args ret body ->
    let
      r = rewriteCallStmts ns localToId targets (Set.fromFoldable (map _.name args)) 0 body
    in
      { decl: decl { expression = PhpCompactLoop name args ret r.stmts }, used: r.used }
  PhpGlobalAssign name expr ->
    let
      r = rewriteInExpr ns localToId targets 0 expr
    in
      { decl: decl { expression = PhpGlobalAssign name r.expr }, used: r.used }
  _ -> { decl, used: Set.empty }
