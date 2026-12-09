# Codegen tests

Run `npm run build` after any compiler change, then run the full codegen suite
(Node test runner, concurrency 1):

```sh
npm run test:codegen
```

Target a single file directly with `node --test`:

```sh
node --test tests/codegen/direct/enum-regions.mjs
node --test tests/codegen/cli/cache-cli.mjs
node --test tests/codegen/ffi/missing-ffi.mjs
```

These suites verify the PHP code generator, optimization passes, CLI driver,
and FFI boundaries. Performance benchmarks live in `altbak.pub`, and imported
PureScript compiler passing fixtures run through `npm run test:passing`.

## Families

| Directory | Responsibility |
| --- | --- |
| [direct/](direct/) | TAST passes, CodeGen lowerings, PHP AST passes, data representations, and printed code. |
| [cli/](cli/) | CLI flags, module cache, file emission, diagnostics, build profiles, and runner control. |
| [ffi/](ffi/) | Foreign value adaptation, idiomatic and legacy FFI contracts, missing exports, and shared runtime. |

Direct tests may also exercise an FFI boundary or execute generated PHP; the
family reflects the primary entry point rather than strict isolation. The
`test:codegen` npm script discovers every `.mjs` file across all three
directories.

## Shared fixtures and conventions

- `fixtures/cli.mjs` — `temporaryRoot`, `runPhp`, `snapshotFiles`, and
  `snapshotText` for CLI and file-emission tests.
- `fixtures/cache-inputs.mjs` — minimal typed CoreFn builders (`corefn`,
  `writeFixture`) for module-cache and CLI driver tests.
- `fixtures/runtime.mjs` — `withRuntime` and `moduleBlock` to wrap printed
  modules with the shared global runtime outside a full output directory.
- `fixtures/tast-builders.mjs` — shared TAST/CoreFn syntax builders (`v`, `loc`,
  `lit`, `app`, `abs`, `ctor`, `productCtor`, `prop`, `isTag`, primitive
  operators), `makeModule` / `render`, standard library ADT and `CodeUnits`
  stubs (`stdAdtStubs`, `orderingStub`, `codeUnitsStub`), and PHP execution
  helpers (`runPhp`, `runPhpWithStubs`).
- CLI tests invoke `bin/phpurs.js` by default; set `PHPURS_TEST_CLI` to verify
  another executable exposing the same interface (such as `bin/phpurs-native`).
- Correctness tests run PHP with OPcache CLI disabled
  (`-d opcache.enable_cli=0`).
- Every test cleans up temporary directories via `temporaryRoot`, `t.after`, or
  `finally`.
- Tests stay self-contained against local compiled output, with no dependency
  on external application trees or machine-specific paths.
- Failure messages name the fixture and contract under test; avoid implicit
  expectations on directory order or wall-clock timing.

All `.mjs` scripts here are formatted as part of `npm run format` and checked
by `npm run format:check`.

## Properties, coverage, and smoke tests

- `direct/properties.mjs` — five `fast-check` suites covering
  `children`/`mapChildren` identity, free-variable monotonicity, rename
  composition, cache-key determinism/sensitivity, and printer invariants (no
  error markers, balanced delimiters).
- `npm run test:coverage` — runs `c8` over `output/Phpurs.*` with text and JSON
  summaries (non-blocking in CI; 70% statement target on core modules).
- `npm run test:tast-smoke` — compiles and executes a smoke fixture against the
  TAST fork and sibling `phpurs-*` packages, skipping cleanly when absent.

## Pass and lowering contracts

Each pass has a direct test suite covering its proof or pattern match,
generated PHP invariants, runtime semantics, and fallback guards. The golden
corpus (`tests/golden/`) freezes printed output for representative cases,
`direct/pass-protocol.mjs` covers shared pass guards and traversal, and
`direct/ast-traversal.mjs` verifies traversal across every `PhpExpr`
constructor.

### TAST passes

| Pass | Contracts covered | Test |
| --- | --- | --- |
| `PartialBindings` | producer grammar, scalar callback, idempotence, budgets | `direct/partial-bindings.mjs` |
| `ThunkFusion` | literal/captured seeds, lexical scope, evaluation order, negative guard, budgets | `direct/thunk-fusion.mjs` |
| `StateFusion` | layout, helpers, projections, refusals, numeric comparisons, budgets | `direct/state-fusion.mjs` |
| `CallbackSpecialization` | fold shape, native callback, arity, public contracts, budgets | `direct/callback-specialization.mjs` |
| `ArrayCallbacks` | source contracts, folds/filters, order, fallbacks, budgets | `direct/array-callbacks.mjs` |
| `EnumRegions` | region proof, refusals, scalar/nullable layouts, budgets | `direct/enum-regions.mjs`, golden `adt` |
| `Simplify` | Branch-App commutation, Ord deforestation, record/ctor scalarization, `composeImpl`, empty-string check, `Data.Lazy` fusion guards, saturated `LetRec` uncurrying, case-of-case | `direct/simplify.mjs` |
| `LetRecLift` | mutual local `LetRec` and `UncurriedAbs` `LetRec` lifting to private workers | `direct/let-rec-lift.mjs` |
| `GenericDeforest` | `Data.Generic.Rep` elimination for `genericEq`, `genericCompare` (with numeric-string parity), and `genericShow` | `direct/generic-deforest.mjs` |

### CodeGen lowerings

| Lowering | Contracts covered | Test |
| --- | --- | --- |
| `ArrayLoops` | map/filter/fold fusion, `composeImpl` indexed folds, `enumFromTo`, `List` pipelines, `sortWith`, `nub`, `foldM` (`Either`/`Effect`), sparse/iterator parity | `direct/array-loops.mjs` |
| `EffectLoops` | `Effect.forE`, `monadRecEffect.tailRecM`, Branch-of-Abs Effect-TCO repeatability, `Effect.Exception` `try`/`catchException` | `direct/effect-loops.mjs` |
| `PureLoops` | `tailRec` and `tailRecM` (`Either`/`Maybe`), parallel record scalarization, escaping-state fallback | `direct/pure-loops.mjs` |
| `STArray` | `Data.Array.ST` intrinsics, `EffectBind` `Maybe` deforestation, local non-escaping unboxing, escape fallbacks | `direct/st-array-intrinsics.mjs` |
| `Strings` | `Data.String.{CodePoints, Common, Regex}` intrinsics, `length (split ...)` fusion, ASCII fast paths | `direct/string-intrinsics.mjs` |
| `Intrinsics` | `Number`/`Enum`/`Lazy`/`STArray`/`UncurriedFn` lowering, bounded vs unbounded int32 multiply parity, `charToEnum`/`CodeUnits` `Maybe` deforestation, lambda shadowing, fast currying wrappers, sibling FFI runtime helpers | `direct/intrinsics-and-printer.mjs`, `direct/ffi-runtime-helpers.mjs` |

### PHP passes

| Pass | Contracts covered | Test |
| --- | --- | --- |
| `TailInline` | evaluation order, scopes, joins, arities, budgets | `direct/tail-inline.mjs` |
| `NullableConstructors` | layout selection, public uses, depth/width budgets | `direct/nullable-constructors.mjs` |
| `CopyCleanup` | `pureResult` allowlist, supported children, depth/width budgets, opacity | `direct/copy-cleanup.mjs` |
| `ArrayRefs` | call sites, aliases, mutations, TCO, fixpoint ownership | `direct/array-refs.mjs`, `direct/array-refs-ownership.mjs` |
| `CompactLoops` | capture convergence, raw PHP fallback, budgets | `direct/compact-loops.mjs` |
| `HoistCafs` | closed dictionary prefix static hoisting, 0-arg `Effect` thunk exclusion, global CAF slots for closed closures | `direct/hoist-cafs.mjs` |
| `TcoRecordOpt` | unique-ownership single-clone, cross-field swap staging, caller record immutability | `direct/tco-record-opt.mjs` |
| `OrdSpec` | primitive comparator specialization, `OrdPair` specialization, numeric-string parity, custom `Ord` fallback | `direct/ord-spec.mjs` |
| `ReturnUnbox` | recursive product return unboxing with CAF base-case stripping, escaping boxed fallback | `direct/return-unbox.mjs` |
| `StringCursor` | ASCII cursor fast-path, UTF-16 fallback, negative/over-length drop clamping, devirtualized `countPrefix`, `CodeUnits` length MRU cache | `direct/string-cursor.mjs` |
