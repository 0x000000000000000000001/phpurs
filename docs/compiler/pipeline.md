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
- `npm run build:native` compiles `mu`, PBO, and `phpurs` with `gopurs` and Go
  into `bin/phpurs-native` (standalone native host, parallel goroutine workers).
- The `bin/phpurs` launcher prefers `bin/phpurs-native` when present; set
  `PHPURS_JS=1` to select `bin/phpurs.js`.

Both hosts embed `mu`, PBO, and PHP codegen. Application input selection is
orthogonal to the host:

| Invocation | Input source |
| --- | --- |
| `phpurs --spago --main Main` | Sources resolved from `spago.yaml` / `spago.lock` (`Phpurs.Frontend.SpagoSources`) and compiled in memory by `mu`. |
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
| TAST passes (`runTastPasses`) | All 9 TAST passes + conditional `Simplify` | Skipped (`CodeGen.translateDev`) |
| Constructor lowering & TCO | `translateConstructors`, `analyzeBindings`, `translateBindingGroup` (including `CompactLoops` and Effect-TCO) | Same |
| Post-lowering PHP AST passes (`runPhpPasses`) | All 9 post-lowering PHP passes + contracted Array workers | Skipped |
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
   foreign declarations, derive SHA-256 callback and traversal contracts
   (`Phpurs.Foreign.NativeCallbacks`, `Phpurs.Foreign.Traversals`), and build the
   content-addressed cache plan (`Phpurs.Build.Cache`).
4. **Optimization, translation, and printing (`Main.Generate`, `Phpurs.CodeGen`,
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
5. **Finalization (`Main.Outputs`, `Phpurs.Build.OutputManifest`,
   `Phpurs.Build.ComposerMerge`)**: write entrypoints, shared `runtime.php`,
   optional bundles, merged `composer.json`, and retire obsolete owned PHP files.

## Exact pass order

`Phpurs.CodeGen.translateWithStats` (called via `translateWithContracts`) defines
the authoritative Release pipeline. Order matters because later passes rely on
the rewritten shapes and private-layout proofs produced by earlier ones.

The six protocol-guarded TAST passes share `Phpurs.TastPass.Protocol` (a pure
`BackendModule -> { module_, privateNames }` rewrite with shared module-size
guards, group traversal, scan budget, and private-name helpers) and are tracked
in `Phpurs.CodeGen.Pipeline`. Every numeric safety valve lives in
`Phpurs.Budget`.

### Stage 1: TAST optimization passes (`runTastPasses`)

1. **`Phpurs.TastPass.PartialBindings`** — reuses partial applications inside
   closed, immediately consumed chains.
2. **`Phpurs.TastPass.ThunkFusion`** — fuses immediately forced `Unit -> Int`
   chains into scalar TCO workers (with negative-depth fallback guards).
3. **`Phpurs.TastPass.StateFusion`** — executes proven `State` chains directly in
   private scalar loops (with dynamic-depth guards).
4. **`Phpurs.TastPass.CallbackSpecialization`** — specializes proven same-module
   list folds for native binary `Int` callbacks.
5. **`Phpurs.TastPass.ArrayCallbacks`** — specializes contracted FFI `Array`
   folds and filters and prepares private PHP worker templates.
6. **`Phpurs.TastPass.EnumRegions`** — proves closed local ADT regions and
   produces private scalar, nullable, and packed-array layout metadata.
7. **`Phpurs.TastPass.GenericDeforest`** — compiles `Data.Generic.Rep`
   `genericEq`, `genericCompare`, and `genericShow` directly into `OpIsTag`
   dispatch and field operations with zero intermediate `Inl`/`Inr`/`Product`
   allocations.
8. **`Phpurs.TastPass.Simplify`** — performs general `NeutralExpr` simplifications
   (beta-reduction, `Branch`-`App` commutation, single-call lambda inlining,
   `Ord` deforestation, record/constructor `Let` elimination, `Effect.Ref`/ST
   lowering, `Data.Lazy` fusion, and saturated `LetRec` uncurrying; up to 3
   fixed-point rounds).
9. **`Phpurs.TastPass.LetRecLift`** — unwraps top-level `LetRec`s, eta-expands
   closure-returning wrappers, hoists single-property reads out of recursive
   workers, and lifts non-escaping singleton and mutual (2–6 binding) local
   `LetRec` groups to private module-level workers.
10. **`Phpurs.TastPass.Simplify` (conditional second pass)** — runs only when
    `LetRecLift` introduced at least one lifted worker, flattening top-level
    abstractions and simplifying the newly lifted bindings.

### Stage 2: TCO analysis and lowering (`Phpurs.CodeGen.*`)

11. **`Phpurs.CodeGen.Declarations.translateConstructors`** — emits `final class`
    constructor definitions (with class-constant `TAG` and nullary `$instance`
    singletons; private constructors omit public tags and redundant property type
    checks).
12. **`Phpurs.CodeGen.Bindings.analyzeBindings`** — runs PBO TCO analysis and
    orders recursive binding groups so safe initializers precede recursive calls.
13. **`Phpurs.CodeGen.Declarations.translateBindingGroup` / `Phpurs.CodeGen.Expr`**
    — lowers declarations, expressions, intrinsics, Effect-TCO, and pure/effect/array
    loops into `PhpDecl`s. **`Phpurs.PhpPass.CompactLoops`** runs here while
    emitting eligible top-level recursive pure functions.
14. **Internal signature stripping (`stripInternalSignature`)** — removes redundant
    scalar PHP parameter/return checks on proven private workers before terminal
    inlining, while preserving signatures on `StateFusion` depth guards and
    `CallbackSpecialization` copies.

### Stage 3: Post-lowering PHP AST passes (`runPhpPasses`)

15. **`Phpurs.PhpPass.TailInline`** — simplifies terminal control flow and
    inlines eligible leaf bodies at bounded call sites.
16. **Private-worker hiding (`hidePrivateWorker`)** — converts private workers
    from `PhpNativeFunction` to `PhpPrivateFunction` (no `$GLOBALS` export).
17. **`Phpurs.PhpPass.NullableConstructors`** — lowers proven private empty
    constructors from `EnumRegions` to `null`.
18. **`Phpurs.PhpPass.CopyCleanup`** — removes redundant local copies using
    private-region worker and constructor metadata.
19. **`Phpurs.PhpPass.ArrayRefs`** — promotes owned packed-array worker
    parameters to PHP `&` references and rewrites eligible node rebuilds in place.
20. **`Phpurs.PhpPass.HoistCafs`** — lazily floats closed pure subexpressions
    (CAFs) out of value-taking functions and TCO loops into per-call or static
    slots (never out of 0-arg `Effect` thunks).
21. **`Phpurs.PhpPass.TcoRecordOpt`** — scalarizes non-escaping TCO record-literal
    accumulators and applies unique-ownership single-clone in-place updates for
    TCO record updates.
22. **`Phpurs.PhpPass.StringCursor`** — introduces an ASCII-guarded integer offset
    cursor (`$__sc_off`) for TCO loops consuming a `String` via
    `Data.String.CodeUnits`, with an untouched UTF-16 fallback loop.
23. **`Phpurs.PhpPass.OrdSpec`** — specializes polymorphic `Ord` workers and
    composite `Ord` closures for canonical primitive comparators (`ordInt`,
    `ordString`, `ordChar`, `ordBoolean`) and primitive pairs behind a single
    pointer-identity guard.
24. **`Phpurs.PhpPass.ReturnUnbox`** — unboxes 2–4 field product returns of
    intra-module workers via `&` out-parameters (`__phpurs_unboxed`) at
    non-escaping call sites.
25. **Array worker emission** — contracted `ArrayCallbacks` private `foreach`
    worker templates are appended *after* `runPhpPasses` so ownership and inlining
    passes never misinterpret raw template bodies; their arities are merged into
    `PhpFile.arities` before printing.

## Key contract notes

- **Idempotent fallbacks (`ThunkFusion`, `StateFusion`):** negative-depth guards
  keep their fallback as nested applications rather than flattened calls so a
  rescan can never re-fuse its own fallback (see the
  [captured-seed audit](../../audit/2026-10-05/scalar-seeds/report.md) and
  [state-fusion audit](../../audit/2026-10-06/state-fusion/report.md)).
- **SHA-256 FFI evidence (`Phpurs.Foreign.NativeCallbacks`,
  `Phpurs.Foreign.Traversals`):** `CallbackSpecialization` and `ArrayCallbacks`
  require reviewed SHA-256 hashes and matching signatures derived from the same
  captured FFI bytes used for emission and cache keys (covering
  `Data.Semiring.{intAdd,intMul}`, `Data.Foldable.foldlArray`, and
  `Data.Array.filterImpl`). Unrecognized bytes fall back cleanly to ordinary FFI
  calls (see [callback-specialization audit](../../audit/2026-10-06/callback-specialization/report.md)
  and [array-callbacks audit](../../audit/2026-10-06/array-callbacks/report.md)).
- **Closed record-update fusion (`Phpurs.CodeGen.Expr.Update`):** reconstructs a
  new record directly only when `Typed` yields a closed `Record (Row fields Nothing)`,
  every label is updated once, and nested updates target the same local root.
  Partial updates and open rows retain the clone-and-assign path (see the
  [record-updates audit](../../audit/2026-10-19/record-updates/report.md)).
