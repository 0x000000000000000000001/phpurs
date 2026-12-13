-- | Same-module static specialization pass on `NeutralExpr`:
-- | 1. Specializes self-recursive functions on loop-invariant static
-- |    dictionary/record/lambda parameters into private worker-wrapper copies.
-- | 2. Inlines non-recursive higher-order CPS/dictionary functions at call
-- |    sites and projects fields from module-local static record dictionaries.
module Phpurs.TastPass.StaticSpec
  ( StaticSpecResult
  , optimize
  ) where

import Prelude

import Data.Set (Set)
import Data.Set as Set
import Phpurs.TastPass.Protocol (smallModule)
import Phpurs.TastPass.StaticSpec.NonRecInline (inlineModule)
import Phpurs.TastPass.StaticSpec.RecSpec (specializeModule)
import Phpurs.TastPass.StaticSpec.Support (collectStaticDicts)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident)

type StaticSpecResult =
  { module_ :: BackendModule
  , privateNames :: Set Ident
  , changed :: Boolean
  }

optimize :: BackendModule -> StaticSpecResult
optimize mod
  | not (smallModule mod) = { module_: mod, privateNames: Set.empty, changed: false }
  | otherwise =
      let
        dicts0 = collectStaticDicts mod
        recRes = specializeModule dicts0 mod
        mod1 = recRes.result.module_
        dicts1 = if recRes.changed then collectStaticDicts mod1 else dicts0
        inlRes = inlineModule dicts1 mod1
      in
        { module_: inlRes.module_
        , privateNames: recRes.result.privateNames
        , changed: recRes.changed || inlRes.changed
        }
