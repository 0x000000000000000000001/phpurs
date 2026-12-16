# Pipeline, modes, and pass order

This guide covers compiler hosts, application input selection, Release vs `--dev`
compilation modes, and the exact execution order of TAST and PHP AST passes.
Per-pass contract cards live in [passes.md](passes.md); the generated 10-layer
module inventory is in [source-map.md](source-map.md).

## Compiler hosts and application inputs

The compiler is written in PureScript and ships as two hosts that produce
byte-for-byte identical PHP output:

- `npm run build` compiles `src/` with the checkout's npm `purs` + Spago and
  bundles `bin/phpurs.js` (Node.js host, sequential execution).
- `npm run build:native` compiles `mu`, PBO, and `phpurs` with `purust` and Rust
  into `bin/phpurs-native` (standalone native host, parallel worker threads; an
  alternative Go host build remains available via `npm run build:native:go`).
- The `bin/phpurs` launcher prefers `bin/phpurs-native` when present; set
  `PHPURS_JS=1` to select `bin/phpurs.js`.

Both hosts embed `mu`, PBO, and PHP codegen. Application input selection is
orthogonal to the host:

| Invocation | Input source |
| --- | --- |
| `phpurs --spago --main Main` | Sources resolved from `spago.yaml` / `spago.lock` (`Phpurs.Frontend.SpagoSources`, `SpagoLock`, `SpagoYaml`) and compiled in memory by `mu`. |
| `phpurs --sources 'src/**/*.purs' --main Main` | Explicit source globs compiled by `mu` (repeatable for dependencies). |
| `phpurs --from-corefn --main Main` | Pre-generated TAST `corefn.json` files under `--output` (default `output`). |
| `phpurs --main Main` | Uses existing TAST files when present; otherwise invokes `mu` when `spago.yaml` is found, or loads existing TAST without a workspace. |

`--spago` and `--sources` take precedence over `--from-corefn`. `--spago-test`
includes test sources, and `--emit-tcorefn` writes TAST files produced by `mu`.
When using `--from-corefn`, files must come from the TAST-capable `purs` fork
(carrying `dataDecls`, `classDecls`, and `typeTable`); upstream untyped CoreFn is
ignored. Keep `node_modules/.bin` off an application's `PATH` when invoking the
TAST fork so the host build's upstream `purs` is not picked up by mistake.

See [development.md](../development.md) for local PBO/mu checkouts and host build
prerequisites.

## Compilation modes: Release vs `--dev`

`Main.Generate` selects the compilation mode across both PBO and PHPurs:

| Stage | Release (default) | `--dev` |
| --- | --- | --- |
| PBO optimization profile | `Release` (full inlining and rewrite passes) | `Dev` (lightweight optimization profile) |
| TAST passes (`CodeGen.Pipeline.runTastPipeline`) | All 12 TAST passes + conditional `Simplify` rounds | Skipped (`CodeGen.translateDev`) |
| Constructor lowering & TCO | `translateConstructors`, `analyzeBindings`, `translateBindingGroupWith` (including `CompactLoops` and Effect-TCO) | Same |
| Post-lowering PHP AST passes (`PhpPass.Pipeline.runPhpPasses`) | All 16 post-lowering stages (15 passes + `hidePrivateWorker`) + contracted Array/sieve workers | Skipped |
| FFI wrappers, arity table, printing, cache, manifest | Full semantics preserved | Full semantics preserved |

`CodeGen.translateDev` keeps constructor lowering, PBO TCO analysis, expression
and loop lowering, arity computation, and FFI semantics intact while bypassing
whole-module TAST and PHP AST optimization passes for fast iteration.

## End-to-end build stages

1. **Input capture (`Main.Inputs`, `Phpurs.Frontend.*`, `Phpurs.Build.Inputs`)**:
   compile sources with `mu` or load and hash TAST `corefn.json` files once.
2. **Reachability selection (`Main.Selection`)**: keep the union of CoreFn import
   closures rooted at the target main module(s) (or all modules when no main
   exists).
3. **Preparation (`Main.Prepare`)**: discover package/FFI roots once
   (`Phpurs.Build.PackagePaths`), read and hash FFI files for modules with
   foreign declarations, check missing FFI files/exports, Composer manifests,
   FFI PHP namespaces, and `spago.yaml` `censorProjectWarnings`
   (`Phpurs.Build.FfiDiagnostics`, `Phpurs.Build.ComposerDiagnostics`), derive
   SHA-256 callback and traversal contracts (`Phpurs.Foreign.NativeCallbacks`,
   `Phpurs.Foreign.Traversals`), and build the content-addressed cache plan
   (`Phpurs.Build.Cache`).
4. **Optimization, translation, and printing (`Main.Generate`, `Main.GenerateNative`, `Phpurs.CodeGen`,
   `Phpurs.Printer`)**:
   - On cache hit, `Phpurs.Build.ModuleState` restores the `BackendModule`, local
     arities, and printed PHP directly.
   - On cache miss, PBO optimizes the module, `Phpurs.CodeGen` translates it to a
     `PhpFile`, `Phpurs.Foreign` assembles any foreign module, and
     `Phpurs.Printer` renders modular and/or bundle PHP.
   - On the Go host (`Phpurs.Build.Parallel.defaultJobs > 1`), PBO optimization,
     module translation, and PHP printing run in parallel worker pools; canonical
     arity merging and bundle concatenation remain deterministic in topological
     module order.
5. **Finalization (`Main.Outputs`, `Phpurs.Build.OutputManifest`)**: write
   entrypoints, shared `runtime.php`, optional bundles, and retire obsolete
   owned PHP files.

## Exact pass order

`Phpurs.CodeGen.translateWithStats` (called via `translateWithContracts`) defines
the authoritative Release pipeline, delegating TAST passes to
`Phpurs.CodeGen.Pipeline.runTastPipeline` and post-lowering PHP passes to
`Phpurs.PhpPass.Pipeline.runPhpPasses`. Order matters because later passes rely
on the rewritten shapes, private-layout proofs, and compiler-generated markers
established by earlier ones.

The eight protocol-guarded TAST passes share `Phpurs.TastPass.Protocol` (a pure
`BackendModule -> { module_, privateNames }` rewrite with shared module-size
guards, group traversal, scan budget, and private-name helpers) and are tracked
in `Phpurs.CodeGen.Pipeline.passes`. Every numeric safety valve lives in
`Phpurs.Budget`.

### Stage 1: TAST optimization passes (`Phpurs.CodeGen.Pipeline.runTastPipeline`)

1. **`Phpurs.TastPass.PartialBindings`**: reuses partial applications inside
   closed, immediately consumed chains.
2. **`Phpurs.TastPass.CountedEndoFusion`**: fuses closed iterated endofunction
   composition chains applied to scalar `Int -> Int` callbacks into guarded
   counted TCO loops.
3. **`Phpurs.TastPass.ThunkFusion`**: fuses immediately forced `Unit -> Int`
   chains into scalar TCO workers (with negative-depth fallback guards).
4. **`Phpurs.TastPass.StateFusion`**: executes proven `State` chains directly in
   private scalar loops (with dynamic-depth guards).
5. **`Phpurs.TastPass.ListFusion`**: deforests local 2-constructor list
   `range -> filter -> fold` pipelines, `Data.Array.rangeImpl` folds
   (`ArrayRange`), and progression sieves (emitting guarded `phpWorkers`).
6. **`Phpurs.TastPass.CallbackSpecialization`**: specializes proven same-module
   list folds for native binary `Int` callbacks.
7. **`Phpurs.TastPass.ArrayCallbacks`**: specializes contracted FFI `Array`
   folds and filters and prepares private PHP worker templates.
8. **`Phpurs.TastPass.EnumRegions`**: proves closed local ADT regions and
   produces private scalar, nullable, and packed-array layout metadata.
9. **`Phpurs.TastPass.GenericDeforest`**: compiles `Data.Generic.Rep`
   `genericEq`, `genericCompare`, and `genericShow` directly into `OpIsTag`
   dispatch and field operations with zero intermediate `Inl`/`Inr`/`Product`
   allocations.
10. **`Phpurs.TastPass.Simplify`**: performs general `NeutralExpr`
    simplifications (top-level HOF specialization `PartialHof`, outer `Abs`
    flattening `TopLevel`, self-recursive `Abs` floating `Hoist`, beta-reduction,
    `Branch`-`App` and `CaseOfCase` commutation, `ChurchBranch` multi-consumer
    fusion, `RecordBuilder` compile-time folding, `Trichotomy` folding,
    single-call and `JoinPoint` inlining, `OrdDeforest`, record/constructor `Let`
    elimination, `Effect.Ref`/ST and monad-transformer `Effects` lowering,
    `Data.Lazy` fusion, and saturated `LetRec` uncurrying; up to
    `Budget.simplifyMaxRounds` = 3 fixpoint rounds).
11. **`Phpurs.TastPass.StaticSpec`**: specializes recursive functions called
    with statically known dictionary/record or closure arguments (up to two
    rounds, interleaved with `Simplify` whenever a specialization is emitted).
12. **`Phpurs.TastPass.LetRecLift`**: unwraps top-level `LetRec`s, eta-expands
    closure-returning wrappers (`EtaExpand`), lifts top-level dictionary methods
    (`DictLift`), floats `EffectDefer` out of pure branches (`EffectFloat`),
    hoists single-property reads out of recursive workers (`PropHoist`), and
    lifts non-escaping singleton and mutual (up to `Budget.letRecLiftMaxRounds`
    bindings) local `LetRec` groups to private module-level workers.
13. **`Phpurs.TastPass.Simplify` (conditional final pass)**: runs only when
    `LetRecLift` introduced at least one lifted worker, flattening top-level
    abstractions and simplifying the newly lifted bindings.

### Stage 2: TCO analysis and lowering (`Phpurs.CodeGen.*`)

14. **`Phpurs.CodeGen.Declarations.translateConstructors`**: emits `final class`
    constructor definitions (with class-constant `TAG` and nullary `$instance`
    singletons; private constructors omit public tags and redundant property type
    checks).
15. **`Phpurs.CodeGen.Bindings.analyzeBindings`**: runs PBO TCO analysis and
    orders recursive binding groups so safe initializers precede recursive calls.
16. **`Phpurs.CodeGen.Declarations.translateBindingGroupWith` / `Phpurs.CodeGen.Expr`**:
    lowers declarations, expressions, intrinsics, Effect-TCO, and pure/effect/array
    loops into `PhpDecl`s (keeping buffered `__tco_var_*` slots when a module has
    private constructors so `ArrayRefs` can promote loop carriers).
    **`Phpurs.PhpPass.CompactLoops`** runs here while emitting eligible top-level
    recursive pure functions.
17. **Internal signature stripping (`stripInternalSignature`)**: removes redundant
    scalar PHP parameter/return checks on proven private workers before terminal
    inlining, while preserving signatures on `CountedEndoFusion` and `StateFusion`
    depth guards (`checkedDepths`) and `CallbackSpecialization` copies.

### Stage 3: Post-lowering PHP AST passes (`Phpurs.PhpPass.Pipeline.runPhpPasses`, 16 stages)

18. **Stage 1, `Phpurs.PhpPass.TailInline.optimize`**: simplifies terminal
    control flow and inlines eligible leaf bodies before private workers are
    hidden.
19. **Stage 2, `hidePrivateWorker`**: converts TAST-proven private workers from
    `PhpNativeFunction` to `PhpPrivateFunction` (no `$GLOBALS` export).
20. **Stage 3, `Phpurs.PhpPass.NullableConstructors.lower`**: lowers proven
    private empty constructors from `EnumRegions` to `null`.
21. **Stage 4, `Phpurs.PhpPass.CopyCleanup.optimize`**: removes redundant local
    copies using private-region worker and constructor metadata.
22. **Stage 5, `Phpurs.PhpPass.ArrayRefs.optimize`**: promotes owned packed-array
    and owned-node worker parameters to PHP `&` references and rewrites eligible
    single- and multi-node rebuilds in place (skipping nulled constructors).
23. **Stage 6, `Phpurs.PhpPass.StArrayHoist.foldFile`**: performs early
    null-coalesce and temporary-copy folding ahead of `EffectDirect`.
24. **Stage 7, `Phpurs.PhpPass.EffectDirect.optimize`**: unwraps intra-module
    `Effect`/`ST` thunk functions into direct `f__phpurs_eff` companions and
    inlines compact non-recursive leaves (folding emitted temporaries via
    `StArrayHoist.Fold`).
25. **Stage 8, `Phpurs.PhpPass.TcoRecordOpt.optimize`**: scalarizes non-escaping
    TCO record-literal accumulators (`__srt_*`) and single-clone updates
    (`CloneScalarize`), applies unique-ownership single-clone in-place updates
    (`__owned_*`), and scalarizes `tco_eff_loop_*` flat-record state (`__elt_*`).
26. **Stage 9, `Phpurs.PhpPass.HoistCafs.optimize`**: lazily floats closed pure
    subexpressions into `static $__phpurs_caf_*` (consumed by
    `ReturnUnbox.CafCleanup`) and loop-local `$__phpurs_licm_*` slots (later
    peeled by `PropPromote.PeelLicm`), never hoisting 0-arg `Effect` thunks.
27. **Stage 10, `Phpurs.PhpPass.StringCursor.optimize`**: introduces an
    ASCII-guarded integer offset cursor (`$__sc_off`) and `AsciiIndex` fast paths
    for `Data.String.CodeUnits` TCO loops before `BranchClean` rewrites raw
    `uncons` branch shapes.
28. **Stage 11, `Phpurs.PhpPass.OrdSpec.optimize`**: specializes polymorphic
    `Ord` workers, wrappers (`Guard`), and composite `Ord` closures (`Pairs`) for
    canonical primitive comparators behind a single pointer-identity guard (Phase
    C relies on the pre-`BranchClean` `ordTuple` branch shape).
29. **Stage 12, `Phpurs.PhpPass.ReturnUnbox.optimize`**: unboxes 2..4 field
    product returns via `&` out-parameters (`__phpurs_unboxed`) at non-escaping
    call sites and strips now-dead `static $__phpurs_caf_*` initializers.
30. **Stage 13, `Phpurs.PhpPass.BranchClean.optimize`**: runs dead-code removal,
    tail-branch slot lowering, closed-ADT tag refinement,
    `__tco_*`/`__elt_*`/`__srt_*` staging elimination, COW `snoc`, property CSE,
    ADT switch/hot-arm dispatch, and entry/terminal copy compaction.
31. **Stage 14, `Phpurs.PhpPass.TailInline.optimizePostCleanChanged` (+
    `BranchClean.optimizeChanged`)**: inlines leaf helpers unlocked by stage 13
    into private callers with atomic arguments, re-running `BranchClean` only on
    declarations marked changed.
32. **Stage 15, `RegexCursor` -> `PropPromote` -> `ScalarInduction`**:
    `Phpurs.PhpPass.RegexCursor` matches cleaned regex TCO loops;
    `Phpurs.PhpPass.PropPromote` peels `__owned_*` and `__phpurs_licm_*` guards,
    hoists read-only record/ADT fields, and promotes non-aliasing loop object
    properties; `Phpurs.PhpPass.ScalarInduction` lowers pure constant-step
    integer TCO loops to guarded closed forms.
33. **Stage 16, `Phpurs.PhpPass.StArrayHoist.optimize`**: performs final
    temporary-copy folding and loop-invariant `STArray` reference and
    array-length hoisting.
34. **Private PHP worker emission**: contracted `ArrayCallbacks` `foreach`
    workers and `ListFusion` progression-sieve workers (`tast.arrayWorkers`) are
    appended *after* `runPhpPasses` so ownership and inlining passes never
    misinterpret raw template bodies; their arities are merged into
    `PhpFile.arities` before printing.

## Key contract notes

- **Idempotent fallbacks (`CountedEndoFusion`, `ThunkFusion`, `StateFusion`):**
  negative-depth guards keep their fallback as nested applications rather than
  flattened calls so a rescan can never re-fuse its own fallback (see the
  [captured-seed audit](../../audit/2026-10-05/scalar-seeds/report.md) and
  [state-fusion audit](../../audit/2026-10-06/state-fusion/report.md)).
- **SHA-256 FFI evidence (`Phpurs.Foreign.NativeCallbacks`,
  `Phpurs.Foreign.Traversals`):** `CallbackSpecialization` and `ArrayCallbacks`
  require reviewed SHA-256 hashes (via `Phpurs.Hash`) and matching signatures
  derived from the same captured FFI bytes used for emission and cache keys
  (covering `Data.Semiring.{intAdd,intMul}`, `Data.Foldable.foldlArray`, and
  `Data.Array.filterImpl`). Unrecognized bytes fall back cleanly to ordinary FFI
  calls (see [callback-specialization audit](../../audit/2026-10-06/callback-specialization/report.md)
  and [array-callbacks audit](../../audit/2026-10-06/array-callbacks/report.md)).
- **Closed record-update fusion (`Phpurs.CodeGen.Expr.Update`):** reconstructs a
  new record directly only when `Typed` yields a closed `Record (Row fields Nothing)`,
  every label is updated once, and nested updates target the same local root.
  Partial updates and open rows retain the clone-and-assign path (see the
  [record-updates audit](../../audit/2026-10-19/record-updates/report.md)).
