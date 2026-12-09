-- | General PHP-AST TCO record optimizations:
-- | 1. Nested/flat record literal scalarization for non-escaping TCO loop
-- |    accumulators: unboxes leaf paths before the loop, updates scalar locals
-- |    per iteration, and reconstructs the nested object tree once on exit if
-- |    at least one iteration executed.
-- | 2. Unique-ownership single-clone for non-escaping TCO record updates
-- |    (`$obj = clone $p; $obj->k = ...; $p = $obj; goto tco_loop`): clones `$p`
-- |    once on the first iteration and mutates the uniquely owned copy in place
-- |    on subsequent iterations, staging multi-field RHS reads to preserve
-- |    simultaneous-update semantics.
module Phpurs.PhpPass.TcoRecordOpt (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (any, foldl)
import Data.Maybe (Maybe(..))
import Data.String as String
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpPass.TcoRecordOpt.EffectLoop (optimizeEffectLoops)
import Phpurs.PhpPass.TcoRecordOpt.InPlace (trySingleCloneParam)
import Phpurs.PhpPass.TcoRecordOpt.Scalarize (tryScalarizeParam)
import Phpurs.PhpPass.TcoRecordOpt.Support (hasLabel, hasTryCatch)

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
  PhpGlobalAssign name (PhpFunction caps args ret body) ->
    decl
      { expression = PhpGlobalAssign name (PhpFunction caps args ret (optimizeEffectLoops body)) }
  _ -> decl

optimizeBody :: Array { name :: String, type_ :: String } -> Array PhpExpr -> Array PhpExpr
optimizeBody args body =
  let
    effOpt = optimizeEffectLoops body
  in
    case A.uncons effOpt of
      Just { head: PhpLabel label, tail }
        | String.take 9 label == "tco_loop_"
        , not (any (hasLabel label) tail)
        , not (any hasTryCatch tail) ->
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
