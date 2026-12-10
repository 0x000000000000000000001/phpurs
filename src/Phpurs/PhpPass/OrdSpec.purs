-- | General specialization of polymorphic `Ord` workers for the canonical
-- | primitive comparators (`ordInt`, `ordString`, `ordChar`, `ordBoolean`).
-- |
-- | In `Data.Ord.php`, the canonical comparators for `Int`, `String`, `Char`
-- | and `Boolean` all compute `$x < $y ? LT : ($x === $y ? EQ : GT)` and
-- | register their singleton closures in `$GLOBALS['__phpurs_ord_*_cmp']`.
-- |
-- | This pass identifies:
-- |   A. Closed sets of intra-module functions (`PhpNativeFunction`,
-- |      `PhpUncurriedFunction`, `PhpPrivateFunction`) taking a comparator
-- |      parameter `$c` that is used only in `($c)($a, $b)` ordering tests
-- |      (`instanceof LT / EQ / GT`) or forwarded unchanged to peer functions
-- |      in the set (when the component contains a loop or recursion).
-- |   B. Functions whose leading statement extracts `$c = ($dict)->{'compare'}`
-- |      and uses `$c` exclusively in `Ordering` comparisons inside a loop
-- |      (e.g. `Data.Map.Internal.lookup`, `member`).
-- |
-- | For each specialized function, we emit a `PhpPrivateFunction` clone
-- | (`<name>__phpurs_ord_native`) without `$c`, replacing ordering calls with
-- | bit-exact native PHP `<` / `===` / `!==` comparisons and redirecting peer
-- | calls to their clones. Entry functions dispatch once via a single pointer
-- | identity guard before entering any loop or recursion.
module Phpurs.PhpPass.OrdSpec (optimize) where

import Prelude

import Data.Array as A
import Data.Map as Map
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpFile)
import Phpurs.PhpPass.OrdSpec.Detect (extractFnInfo, findLeadingExtractSpecs, findSpecMap)
import Phpurs.PhpPass.OrdSpec.Pairs (specializeClosureOrd)
import Phpurs.PhpPass.OrdSpec.Rewrite (buildCloneA, buildCloneB, guardDecl)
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
      specB = findLeadingExtractSpecs file.namespace localToId specA fnList

      baseDecls =
        if Map.isEmpty specA && Map.isEmpty specB then file.decls
        else
          let
            clonesA = A.mapMaybe (buildCloneA OrdPrim file.namespace localToId specA) fnList
            clonesB = A.mapMaybe (buildCloneB OrdPrim file.namespace localToId specA specB) fnList
            pairClonesA = A.mapMaybe (buildCloneA OrdPair file.namespace localToId specA) fnList
            pairClonesB = A.mapMaybe (buildCloneB OrdPair file.namespace localToId specA specB)
              fnList
            rewrittenDecls = map (guardDecl file.namespace localToId specA specB) file.decls
          in
            clonesA <> clonesB <> pairClonesA <> pairClonesB <> rewrittenDecls

      -- Phase C: closure-level `($dict)->{'compare'}($a, $b)` specialization
      -- (e.g. `ordTuple`, `ordMaybe`, `ordEither`, composite `Ord` instances).
      finalDecls = map (\d -> d { expression = specializeClosureOrd d.expression }) baseDecls
    in
      file { decls = finalDecls }
