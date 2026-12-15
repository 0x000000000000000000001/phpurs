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
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpPass.HoistCafs.Eligibility
  ( PurityEnv
  , collectPureLocalFns
  , emptyPurityEnv
  , hasLoop
  )
import Phpurs.PhpPass.HoistCafs.Rewrite (hoistBody, hoistNestedFunctions)

optimize :: PhpFile -> PhpFile
optimize file =
  let
    nsPrefix = String.joinWith "_" file.namespace
    purity = (emptyPurityEnv file.namespace)
      { pureLocalFns = collectPureLocalFns file.namespace file.decls }
    Tuple decls' _ = runState (traverse (optimizeDecl purity nsPrefix) file.decls) 0
  in
    file { decls = decls' }

optimizeDecl :: PurityEnv -> String -> PhpDecl -> State Int PhpDecl
optimizeDecl purity nsPrefix decl = case decl.expression of
  PhpNativeFunction name args ret body | A.length args > 0 ->
    hoistDeclBody (PhpNativeFunction name args ret) args body
  PhpUncurriedFunction name args ret body | A.length args > 0 ->
    hoistDeclBody (PhpUncurriedFunction name args ret) args body
  PhpPrivateFunction name args ret body | A.length args > 0 ->
    hoistDeclBody (PhpPrivateFunction name args ret) args body
  PhpCompactLoop name args ret body | A.length args > 0 ->
    hoistDeclBody (PhpCompactLoop name args ret) args body
  PhpGlobalAssign name expr -> do
    expr' <- hoistNestedFunctions purity nsPrefix expr
    pure (decl { expression = PhpGlobalAssign name expr' })
  _ -> pure decl
  where
  hoistDeclBody mk args body = do
    let excluded = Set.fromFoldable (map _.name args)
    body' <- hoistBody purity nsPrefix excluded false (hasLoop body) body
    pure (decl { expression = mk body' })
