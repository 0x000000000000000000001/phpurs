-- | Top-level binding arity discovery and outer lambda flattening for
-- | `Phpurs.TastPass.Simplify`. `flattenTopAbs` is restricted to top-level
-- | bindings so inner callback arities required by `ArrayLoops` and
-- | `tryLowerCompose` stay intact.
module Phpurs.TastPass.Simplify.TopLevel
  ( collectLocalArities
  , flattenTopAbs
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (peel)
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..))
import PureScript.Backend.Optimizer.Syntax as Syn

collectLocalArities :: BackendModule -> Map Ident Int
collectLocalArities mod =
  foldl
    ( \acc g ->
        foldl
          ( \m (Tuple ident expr) -> case peel expr of
              Abs params _ -> Map.insert ident (NEA.length params) m
              _ -> m
          )
          acc
          g.bindings
    )
    Map.empty
    mod.bindings

-- | Flatten nested `Abs` only at top-level binding boundaries (e.g. after
-- | `LetRecLift` lifts an intermediate `LetRec` out of `\x -> let rec ... in \y z -> ...`).
-- | Avoids merging inner callbacks whose declared arity is matched by `ArrayLoops`
-- | or `tryLowerCompose`, or whose partial-application call depth would double.
flattenTopAbs :: NeutralExpr -> NeutralExpr
flattenTopAbs (NeutralExpr syntax) = case syntax of
  Typed ty inner -> NeutralExpr (Typed ty (flattenTopAbs inner))
  Syn.TypeApp inner ty -> NeutralExpr (Syn.TypeApp (flattenTopAbs inner) ty)
  Abs ps body -> case peel body of
    Abs qs innerBody ->
      let
        psArr = NEA.toArray ps
        qsArr = NEA.toArray qs
        pLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) psArr)
      in
        if A.all (\(Tuple _ l) -> not (Set.member l pLvls)) qsArr then
          flattenTopAbs (NeutralExpr (Abs (ps <> qs) innerBody))
        else NeutralExpr (Abs ps body)
    _ -> NeutralExpr (Abs ps body)
  other -> NeutralExpr other
