-- | Lazy hoisting of pure closed subexpressions (CAFs) out of value-taking
-- | functions and TCO loops.
-- |
-- | PureScript inlining can move top-level dictionary trees and constant decoder
-- | combinators inside loops and repeatedly called closures. This pass floats
-- | closed, pure expressions built from standard pure modules into lazy
-- | per-call slots (for TCO loops) or function-local static slots (for
-- | value-taking functions with `length args > 0`). It never floats out of
-- | 0-arg Effect thunks (`function() { ... }`).
module Phpurs.PhpPass.HoistCafs (optimize) where

import Prelude

import Control.Monad.State (State, runState)
import Data.Array as A
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpPass.HoistCafs.Eligibility (hasLoop)
import Phpurs.PhpPass.HoistCafs.Rewrite (hoistBody, hoistNestedFunctions)
import Phpurs.PhpPass.HoistCafs.Slots (traverseArray)

optimize :: PhpFile -> PhpFile
optimize file =
  let
    nsPrefix = String.joinWith "_" file.namespace
    Tuple decls' _ = runState (traverseArray (optimizeDecl nsPrefix) file.decls) 0
  in
    file { decls = decls' }

optimizeDecl :: String -> PhpDecl -> State Int PhpDecl
optimizeDecl nsPrefix decl = case decl.expression of
  PhpNativeFunction name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix (argSet args) false (hasLoop body) body
    pure (decl { expression = PhpNativeFunction name args ret body' })
  PhpUncurriedFunction name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix (argSet args) false (hasLoop body) body
    pure (decl { expression = PhpUncurriedFunction name args ret body' })
  PhpPrivateFunction name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix (argSet args) false (hasLoop body) body
    pure (decl { expression = PhpPrivateFunction name args ret body' })
  PhpCompactLoop name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix (argSet args) false (hasLoop body) body
    pure (decl { expression = PhpCompactLoop name args ret body' })
  PhpGlobalAssign name expr -> do
    expr' <- hoistNestedFunctions nsPrefix expr
    pure (decl { expression = PhpGlobalAssign name expr' })
  _ -> pure decl
  where
  argSet args = Set.fromFoldable (map _.name args)
