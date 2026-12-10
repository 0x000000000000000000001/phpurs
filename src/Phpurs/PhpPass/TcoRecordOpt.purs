-- | General PHP-AST TCO record optimizations:
-- | 1. Nested/flat record literal scalarization for non-escaping TCO loop
-- |    accumulators (`Scalarize`): unboxes leaf paths before the loop, updates
-- |    scalar locals per iteration, and reconstructs the object tree once on
-- |    exit if at least one iteration executed.
-- | 2. Unique-ownership single-clone for non-escaping TCO record updates
-- |    (`InPlace`): clones `$p` once on the first iteration and mutates the
-- |    owned copy in place on subsequent iterations, staging multi-field RHS
-- |    reads to preserve simultaneous-update semantics.
-- | 3. Flat-record state scalarization for `Effect`/`ST` `tailRecM` loops
-- |    (`EffectLoop`): replaces per-iteration `(object)[...]` state allocations
-- |    in `tco_eff_loop_*` loops with scalar locals and `__elt_*` staging temps.
module Phpurs.PhpPass.TcoRecordOpt (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..), isJust)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (hasTryCatch)
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.TcoRecordOpt.EffectLoop (optimizeEffectLoops)
import Phpurs.PhpPass.TcoRecordOpt.InPlace (trySingleCloneParam)
import Phpurs.PhpPass.TcoRecordOpt.Scalarize (tryScalarizeParam)
import Phpurs.PhpPass.TcoRecordOpt.Support (hasLabel)

optimize :: PhpFile -> PhpFile
optimize file = file { decls = map optimizeDecl file.decls }

optimizeDecl :: PhpDecl -> PhpDecl
optimizeDecl decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl { expression = PhpNativeFunction name args ret (optimizeBody args body) }
  PhpPrivateFunction name args ret body ->
    decl { expression = PhpPrivateFunction name args ret (optimizeBody args body) }
  PhpUncurriedFunction name args ret body ->
    decl { expression = PhpUncurriedFunction name args ret (optimizeBody args body) }
  PhpGlobalAssign name rhs ->
    decl { expression = PhpGlobalAssign name (optimizeNested rhs) }
  _ -> decl

optimizeNested :: PhpExpr -> PhpExpr
optimizeNested = case _ of
  PhpFunction caps args ret body ->
    PhpFunction caps args ret (optimizeEffectLoops (map optimizeNested body))
  PhpCompactFunction caps args ret body ->
    PhpCompactFunction caps args ret (optimizeEffectLoops (map optimizeNested body))
  other -> mapChildren optimizeNested other

optimizeBody :: Array { name :: String, type_ :: String } -> Array PhpExpr -> Array PhpExpr
optimizeBody args body =
  let
    effOpt = optimizeEffectLoops body
  in
    case A.uncons effOpt of
      Just { head: PhpLabel label, tail }
        | isJust (String.stripPrefix (Pattern "tco_loop_") label)
        , not (any (hasLabel label) tail)
        , not (hasTryCatch tail) ->
            let
              paramNames = A.mapMaybe
                (\a -> if a.type_ == "&" then Nothing else Just a.name)
                args
              -- Try Sub-pass A (literal scalarization), then Sub-pass B (single-clone)
              -- on each eligible parameter.
              step acc p = case tryScalarizeParam label p acc of
                Just next -> next
                Nothing -> case trySingleCloneParam label p acc of
                  Just next -> next
                  Nothing -> acc
            in
              foldl step effOpt paramNames
      _ -> effOpt
