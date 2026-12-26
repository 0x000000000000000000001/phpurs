-- | General specialization of polymorphic `Ord` workers for the canonical
-- | primitive comparators (`ordInt`, `ordString`, `ordChar`, `ordBoolean`) and
-- | lexicographic primitive pair comparators (`OrdPair`).
-- |
-- | In `Data.Ord.php`, the canonical comparators for `Int`, `Char` and `Boolean`
-- | compute `$x < $y ? LT : ($x === $y ? EQ : GT)` while `String` uses `\strcmp`,
-- | registering their singleton closures in `$GLOBALS['__phpurs_ord_*_cmp']`.
-- |
-- | This pass executes three phases:
-- |   A. Interprocedural specialization of closed sets of intra-module functions
-- |      taking a comparator parameter `$c` used only in `($c)($a, $b)` ordering
-- |      tests (`instanceof LT / EQ / GT`) or forwarded unchanged to peers.
-- |   B. Leading `$c = ($dict)->{'compare'}` loop specialization for functions
-- |      not already specialized in Phase A (e.g. `Data.Map.Internal.lookup`).
-- |   C. Closure-level `($dict)->{'compare'}($a, $b)` specialization (e.g.
-- |      `ordTuple`, `ordMaybe`, `ordEither`), tagging canonical lexicographic
-- |      primitive pair comparators in `$GLOBALS['__phpurs_ord_pair_prim_cmp']`.
-- |
-- | For each Phase A/B target, we emit `PhpPrivateFunction` clones for both
-- | primitive (`__phpurs_ord_native`) and pair (`__phpurs_ord_pair`) comparators
-- | and guard the original entry with single pointer-identity checks.
module Phpurs.PhpPass.OrdSpec (optimize) where

import Prelude

import Data.Array as A
import Data.Map as Map
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpFile)
import Phpurs.PhpPass.OrdSpec.Detect (extractFnInfo, findLeadingExtractSpecs, findSpecMap)
import Phpurs.PhpPass.OrdSpec.Guard (guardDecl)
import Phpurs.PhpPass.OrdSpec.Pairs (specializeClosureOrd)
import Phpurs.PhpPass.OrdSpec.Rewrite (buildCloneA, buildCloneB)
import Phpurs.PhpPass.OrdSpec.Support (OrdMode(..))

optimize :: PhpFile -> PhpFile
optimize file =
  if A.null file.namespace then file
  else
    let
      modPrefix = String.joinWith "_" file.namespace <> "_"
      existingIds = Set.fromFoldable (map _.identifier file.decls)
      fnList = A.mapMaybe (extractFnInfo modPrefix existingIds) file.decls
      fnMap = Map.fromFoldable (map (\f -> Tuple f.declId f) fnList)
      localToId = Map.fromFoldable (map (\f -> Tuple f.localName f.declId) fnList)

      -- Phase A: interprocedural comparator-parameter specialization.
      specA = findSpecMap file.namespace localToId fnMap fnList

      -- Phase B: leading `$c = ($dict)->{'compare'}` loop specialization
      -- for functions not already specialized in Phase A.
      specB = findLeadingExtractSpecs file.namespace localToId fnMap specA fnList

      baseDecls =
        if Map.isEmpty specA && Map.isEmpty specB then file.decls
        else
          let
            clonesA = A.mapMaybe (buildCloneA OrdPrim file.namespace localToId specA) fnList
            clonesB = A.mapMaybe (buildCloneB OrdPrim file.namespace localToId specA specB) fnList
            strClonesA = A.mapMaybe (buildCloneA OrdStr file.namespace localToId specA) fnList
            strClonesB = A.mapMaybe (buildCloneB OrdStr file.namespace localToId specA specB) fnList
            pairClonesA = A.mapMaybe (buildCloneA OrdPair file.namespace localToId specA) fnList
            pairClonesB = A.mapMaybe (buildCloneB OrdPair file.namespace localToId specA specB)
              fnList
            rewrittenDecls = map (guardDecl file.namespace localToId specA specB) file.decls
          in
            clonesA <> clonesB <> strClonesA <> strClonesB <> pairClonesA <> pairClonesB
              <> rewrittenDecls

      -- Phase C: closure-level `($dict)->{'compare'}($a, $b)` specialization
      -- (e.g. `ordTuple`, `ordMaybe`, `ordEither`, composite `Ord` instances).
      finalDecls = map (\d -> d { expression = specializeClosureOrd d.expression }) baseDecls
    in
      file { decls = finalDecls }
