# PHPurs backend architecture

PHPurs compiles PureScript to typed PHP 8.4+ using the embedded `mu` micro-compiler
(or pre-generated typed CoreFn / `tcorefn` files) and
`purescript-backend-optimizer` (PBO). The compiler itself is written in PureScript
and runs on two hosts sharing the same codebase:

- **Native Go host (`bin/phpurs-native`)**: standalone binary built via `gopurs`
  and Go, executing PBO optimization, translation, and printing in parallel across
  Go goroutines (`Phpurs.Build.Parallel`).
- **Node.js host (`bin/phpurs.js`)**: single-file esbuild bundle running the same
  PureScript code sequentially with byte-for-byte identical PHP output.

This page is the architectural overview. Detailed contracts live in the
[compiler guide](compiler.md), [compiler host FFI boundaries](ffi-boundaries.md),
and the [source map](compiler/source-map.md).

## End-to-end pipeline

```text
PureScript sources (.purs) ──► embedded mu (Phpurs.Frontend.*) ──► typed CoreFn
                                       or
Existing TAST files (output/*/corefn.json)
        │
        ▼
Main.Selection + Main.Prepare (import closure, FFI capture, diagnostics, contracts, cache plan)
        │
        ▼
PBO optimizer (Release or --dev profile; parallel on Go host, sequential on JS)
        │
        ▼
Phpurs.TastPass.*    (12 pure TAST passes via CodeGen.Pipeline; skipped in --dev)
        │
        ▼
Phpurs.CodeGen.*     (TCO analysis, intrinsics, loop lowering, CompactLoops)
        │
        ▼
Phpurs.PhpPass.*     (16-stage PHP AST pipeline via PhpPass.Pipeline; skipped in --dev)
        │
        ▼
Phpurs.Printer.*     (PHP declarations, exact bodies, currying, file assembly, shared runtime)
        │
        ▼
Phpurs.Build.*       (conditional writes, module cache, output manifest, diagnostics)
```

## Domain layers

The compiler source under `src/` is organized into `Main` orchestration, three
core leaf modules (`Phpurs.Budget`, `Phpurs.Hash`, `Phpurs.RuntimeNames`), and
eight domain layers (10 layers total) whose dependency boundaries are enforced
by `npm run check:conventions`:

| Layer | Namespace | Responsibility |
| --- | --- | --- |
| **CLI & Orchestration** | `Main`, `Main.*` | CLI option parsing, project scaffolding (`Init`), frontend selection, reachability filtering, build/watch driver (`Generate`, `GenerateNative`, `Watch`), and output finalization (`Outputs`). |
| **Core Leaves** | `Phpurs.Budget`, `Phpurs.Hash`, `Phpurs.RuntimeNames` | Shared numeric safety valves, SHA-256 content fingerprints, and canonical `\phpurs_*` runtime identifiers available to every layer. |
| **PHP AST** | `Phpurs.PhpAst`, `Phpurs.PhpAst.*` | PHP AST nodes (`PhpParam`, `nonCallableMarker`), shared CFG/liveness/loop analysis (`Analysis`), structural traversals, memoized free variables, AST node metrics, and mangled PHP names. |
| **Frontend** | `Phpurs.Frontend.*` | Embedded `mu` coordination (`Compile`, `MuBridge`, `MuHost`, `MuHost.{Dag,Fs,Pack,Perf}`), pure path helpers (`Path`), and Spago workspace resolution (`SpagoSources`, `SpagoLock`, `SpagoYaml`). |
| **Foreign Function Interface** | `Phpurs.Foreign`, `Phpurs.Foreign.*` | Idiomatic and legacy `$exports` PHP FFI scanning (`PhpScan*`), shared conversions and wrapper scaffolding (`Conversion`, `Wrapper`, `Idiomatic`, `IdiomaticTypes`, `Legacy`), and reviewed SHA-256 contracts (`NativeCallbacks`, `Traversals`). |
| **TAST Passes** | `Phpurs.TastPass.*` | 12 pure `BackendModule` optimization passes, shared pass protocol (`Protocol`), common helpers (`Common.{Names,NeutralExpr,ScalarWorker,Scope,ScopeWalk}`), `GenericDeforest`, `Simplify`, `StaticSpec`, and `LetRecLift`. |
| **Code Generation** | `Phpurs.CodeGen`, `Phpurs.CodeGen.*` | Pass orchestration (`CodeGen`, `Pipeline`), binding/TCO analysis (`Bindings`, `Tco`, `TcoHelpers`, `Effects`), expression lowering (`Expr.*`), direct intrinsics (`Intrinsics.*`), and loop lowering (`Loops.*`, `ScalarRecord`). |
| **PHP AST Passes** | `Phpurs.PhpPass.*` | Ordered 16-stage PHP AST pipeline (`Pipeline`) and 16 passes (`CompactLoops`, `TailInline`, `NullableConstructors`, `CopyCleanup`, `ArrayRefs`, `StArrayHoist`, `EffectDirect`, `TcoRecordOpt`, `HoistCafs`, `StringCursor`, `OrdSpec`, `ReturnUnbox`, `BranchClean`, `RegexCursor`, `PropPromote`, `ScalarInduction`). |
| **Printer & Runtime** | `Phpurs.Printer`, `Phpurs.Printer.*` | Call resolution (`Call`), declarations (`Decl`, `DeclExact`), currying (`Curry`, `Partial`), non-callable proofs (`NonCallable`), file assembly (`File`), entrypoints (`EntryPoint`), and shared global runtime (`Runtime`, `RuntimeBoundary`, `RuntimeFfi`). |
| **Build, Cache & Parallel** | `Phpurs.Build.*` | Content-addressed v1/v2 module caches (`Cache`, `CacheKey`, `ModuleCache`, `ModuleState`, `NativeCache*`, `CacheBin`, `CacheWire*`, `StubCache`), input capture, FFI and Composer diagnostics (`FfiDiagnostics`, `ComposerDiagnostics`), conditional emission (`FileEmission`), output ownership manifest, profiling (`Profile`, `PurmetaProfile`, `PurmetaBudget`, `RewriteLimit`), parallel workers (`Parallel`), and `--watch` polling (`Watch`). |

## Orchestration and parallel execution

- `Main` drives input loading, preparation, generation, and finalization.
  `Main.Init` scaffolds zero-dependency starter projects (`phpurs init`);
  `Main.Options` parses flags and budgets; `Main.Inputs` selects `mu` or existing
  TAST files; `Main.Selection` computes the reachable import closure from target
  mains; `Main.Outputs` writes entrypoints, bundles, runtime, and
  reconciles the ownership manifest; `Main.Watch` implements foreground `--watch`
  rebuilds.
- `Main.Prepare` resolves package and FFI roots once, captures FFI bytes, checks
  FFI and Composer diagnostics (`Phpurs.Build.FfiDiagnostics`,
  `Phpurs.Build.ComposerDiagnostics`, honoring `spago.yaml`
  `censorProjectWarnings`), derives callback and traversal evidence, and plans
  the module cache session.
- `Main.Generate` (and `Main.GenerateNative` for the v2 observation-driven native
  cache on Go) connects PBO's module builder to cache restoration, translation,
  printing, and publication. On the native Go host (`Phpurs.Build.Parallel.defaultJobs > 1`),
  PBO optimization, module translation, and PHP printing run across bounded worker
  pools while canonical arity merging and bundle assembly stay deterministic in
  topological module order. On Node.js, the same pipeline runs sequentially.

See [compiler hosts and application inputs](compiler/pipeline.md#compiler-hosts-and-application-inputs)
for host selection and frontend rules.

## Passes, budgets, and lowering

- `Phpurs.CodeGen` delegates TAST passes to
  [`Phpurs.CodeGen.Pipeline.runTastPipeline`](../src/Phpurs/CodeGen/Pipeline.purs)
  and post-lowering PHP passes to
  [`Phpurs.PhpPass.Pipeline.runPhpPasses`](../src/Phpurs/PhpPass/Pipeline.purs),
  and offers a fast development path (`translateDev`) that skips optional
  whole-module passes while preserving TCO and FFI semantics.
- Eight guarded TAST passes share the [`Phpurs.TastPass.Protocol`](../src/Phpurs/TastPass/Protocol.purs)
  interface (`BackendModule -> { module_, privateNames }`) with shared module-size
  guards, binding traversal, scan limits, and private-name helpers.
  `Phpurs.TastPass.Common.{Names,NeutralExpr,ScalarWorker,Scope,ScopeWalk}` provide shared
  helpers.
- All numeric safety valves (module/group sizes, scanned nodes, fuel, worker and
  copy limits, recursion depth, and width) live in
  [`Phpurs.Budget`](../src/Phpurs/Budget.purs); passes do not hard-code thresholds.
- Every pass contract (proof, rewrite, budgets, fallback, and regression test) is
  documented in [pass contract cards](compiler/passes.md).

## Printing, runtime, and outputs

- `Phpurs.Printer` renders expressions, calls (`Call`), exact-arity bodies
  (`__phpurs_exact`), currying wrappers (`Curry`, `Partial`), first-class
  callables (`fn(...)`), non-callable return proofs (`NonCallable`), and module
  envelopes (`File`).
- `Phpurs.Printer.Runtime`, `Phpurs.Printer.RuntimeBoundary`, and
  `Phpurs.Printer.RuntimeFfi` provide the single shared runtime (`\phpurs_*`
  helpers, `PhpursThenable`, `PhpursCancelToken`, `PhpursExport`). Modular builds
  emit one shared `runtime.php` at the output root; bundles embed it once inside
  a leading global `namespace { ... }` block.
- `Phpurs.Build.ModuleState` publishes fresh and cache-restored modules identically.
  `Phpurs.Build.Cache` connects `Phpurs.Build.CacheKey` plans to
  `Phpurs.Build.ModuleCache` entries (and the in-RAM `--watch` cache).
- `Phpurs.Build.OutputManifest` tracks owned PHP files via byte-exact conditional
  writes (`Phpurs.Build.FileEmission`), preserves user edits, and removes obsolete
  files in active output families after `Main.Outputs` writes entrypoints.

### Entrypoint modes

| Mode | Output | Scope |
| --- | --- | --- |
| Modular (default) | `<Module>/index.php`, `runtime.php`, `<Main>/main.mod.php` | Reachable CoreFn import closure of target main(s). |
| Explicit bundle (`--bundle` / `--bundle-only`) | `<Main>/main.bundle.php` | Single self-contained file with runtime + main closure. |
| Automatic bundle (no `--main`) | `<Main>/main.bundle.php` per exported main + `bundle.php` | Union of all exported mains' closures (or all loaded modules if no main exists). |

## Invariants

- **Purity:** TAST and PHP AST passes never mutate input nodes or perform I/O.
- **Boundary fidelity:** FFI contracts, scalar boundary checks, and PHP error
  behavior are preserved across optimizations.
- **Host parity:** `bin/phpurs.js` and `bin/phpurs-native` produce byte-for-byte
  identical PHP and JSON outputs (`npm run check:identity`).
- **Cache and manifest coherence:** Cold, partial, restored, and `--no-cache`
  builds produce identical outputs and never delete untracked or modified files.
