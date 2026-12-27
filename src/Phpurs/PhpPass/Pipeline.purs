-- | Ordered PHP-AST optimization pipeline and inter-pass contracts.
-- |
-- | Every stage in `runPhpPasses` depends on forms, private-worker metadata,
-- | or compiler-generated markers established by earlier stages. Keep the stage
-- | order and documented inter-pass contracts synchronized when adding or moving
-- | a PHP pass.
module Phpurs.PhpPass.Pipeline
  ( PhpPassMeta
  , hidePrivateWorker
  , runPhpPasses
  ) where

import Prelude

import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpPass.ArrayRefs as ArrayRefs
import Phpurs.PhpPass.BranchClean as BranchClean
import Phpurs.PhpPass.BranchClean.TcoTemps (ClosedAdtMap)
import Phpurs.PhpPass.CopyCleanup as CopyCleanup
import Phpurs.PhpPass.EffectDirect as EffectDirect
import Phpurs.PhpPass.HoistCafs as HoistCafs
import Phpurs.PhpPass.NullableConstructors as Nullable
import Phpurs.PhpPass.OrdSpec as OrdSpec
import Phpurs.PhpPass.PropPromote as PropPromote
import Phpurs.PhpPass.RefScalarize as RefScalarize
import Phpurs.PhpPass.RegexCursor as RegexCursor
import Phpurs.PhpPass.ReturnUnbox as ReturnUnbox
import Phpurs.PhpPass.ScalarInduction as ScalarInduction
import Phpurs.PhpPass.StArrayHoist as StArrayHoist
import Phpurs.PhpPass.StringCursor as StringCursor
import Phpurs.PhpPass.TailInline as TailInline
import Phpurs.PhpPass.TcoRecordOpt as TcoRecordOpt

-- | Whole-module metadata computed during TAST optimization and lowering,
-- | consumed by the PHP-AST passes below.
type PhpPassMeta =
  { privateNames :: Set String
  , regionWorkers :: Set String
  , privateClasses :: Set String
  , nullableClasses :: Map String Boolean
  , arrayParams :: Map String (Set Int)
  , closedAdts :: ClosedAdtMap
  }

-- | Convert TAST-proven private workers from `PhpNativeFunction` into
-- | `PhpPrivateFunction` so later passes and printing omit curried wrappers.
hidePrivateWorker :: Set String -> PhpDecl -> PhpDecl
hidePrivateWorker privateNames d =
  if Set.member d.identifier privateNames then case d.expression of
    PhpNativeFunction name args ret body -> d
      { expression = PhpPrivateFunction name args ret body }
    _ -> d
  else d

-- | Execute the full 16-stage PHP-AST optimization pipeline in order:
-- |   1. `TailInline.optimize`: must precede `hidePrivateWorker` because it
-- |      collects candidates from `PhpNativeFunction`/`PhpUncurriedFunction`.
-- |   2. `hidePrivateWorker`: marks TAST-proven private workers.
-- |   3. `NullableConstructors.lower`: lowers empty private region ctors to `null`.
-- |   4. `CopyCleanup.optimize`: early private-region copy cleanup before `ArrayRefs`.
-- |   5. `ArrayRefs.optimize`: promotes uniquely-owned private array/node params
-- |      to `&` references and rewrites rebuilds in place (skips nulled ctors).
-- |   6. `StArrayHoist.foldFile`: early coalesce/temp folding before `EffectDirect`.
-- |   7. `EffectDirect.optimize`: unwraps direct `Effect`/`ST` thunks and inlines
-- |      compact leaves (emits `__ed_*`/`__ed2_*` temps folded via `StArrayHoist.Fold`).
-- |   8. `TcoRecordOpt.optimize`: scalarizes TCO records (`__srt_*`), single-clones
-- |      updates (`__owned_*`), and scalarizes `tco_eff_loop_*` state (`__elt_*`).
-- |   9. `HoistCafs.optimize`: floats pure closed subexpressions into `static
-- |      $__phpurs_caf_*` (consumed by `ReturnUnbox.CafCleanup`) and loop-local
-- |      `$__phpurs_licm_*` (later peeled by `PropPromote.PeelLicm`).
-- |  10. `StringCursor.optimize`: lowers `CodeUnits` TCO loops + `AsciiIndex`
-- |      fallback before `BranchClean` rewrites raw `uncons` branch shapes.
-- |  11. `OrdSpec.optimize`: specializes primitive/pair `Ord` workers and closures
-- |      (Phase C relies on the pre-`BranchClean` 6-stmt `ordTuple` branch shape).
-- |  12. `ReturnUnbox.optimize`: unboxes 2..4-field product returns via `&` out
-- |      params and strips dead `static $__phpurs_caf_*` inits from stage 9.
-- |  13. `BranchClean.optimize`: CFG cleanup, closed-ADT refinement, `__tco_*`/
-- |      `__elt_*`/`__srt_*` staging elimination, `snoc` COW push, CSE, ADT switches.
-- |  14. `TailInline.optimizePostCleanChanged` (+ `BranchClean.optimizeChanged`
-- |      on dirty declarations): inlines leaf helpers unlocked by stage 13.
-- |  15. `RegexCursor` -> `PropPromote` -> `ScalarInduction`: `RegexCursor` runs
-- |      after `BranchClean` to match cleaned regex loops; `PropPromote` peels
-- |      `__owned_*` and `__phpurs_licm_*` guards (unlocking `ScalarInduction`).
-- |  16. `StArrayHoist.optimize`: final temp folding and `STArray`/length LICM.
runPhpPasses :: PhpPassMeta -> PhpFile -> PhpFile
runPhpPasses meta phpFile =
  let
    inlined = TailInline.optimize phpFile
    privateWorkers = inlined { decls = map (hidePrivateWorker meta.privateNames) inlined.decls }
    nullable = Nullable.lower meta.nullableClasses privateWorkers
    cleaned = CopyCleanup.optimize
      { workers: meta.regionWorkers, constructors: meta.privateClasses }
      nullable
    nonNullPrivateClasses = Set.filter (\c -> Map.lookup c meta.nullableClasses /= Just true)
      meta.privateClasses
    owned = ArrayRefs.optimize meta.arrayParams nonNullPrivateClasses cleaned
    directEff = RefScalarize.optimize (EffectDirect.optimize (StArrayHoist.foldFile owned))
    tcoRec = TcoRecordOpt.optimize directEff
    unboxed = ReturnUnbox.optimize
      (OrdSpec.optimize (StringCursor.optimize (HoistCafs.optimize tcoRec)))
    cleanedBranches = BranchClean.optimize meta.closedAdts unboxed
    afterPostTail = case TailInline.optimizePostCleanChanged cleanedBranches of
      Nothing -> cleanedBranches
      Just { file, changed } -> BranchClean.optimizeChanged changed meta.closedAdts file
    promoted = ScalarInduction.optimize
      (PropPromote.optimize (RegexCursor.optimize afterPostTail))
  in
    StArrayHoist.optimize promoted
