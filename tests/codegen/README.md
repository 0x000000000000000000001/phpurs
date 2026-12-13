# Codegen Tests

Run `npm run build` after any compiler change, then run the full codegen suite
(Node test runner, concurrency 1):

```sh
npm run test:codegen
```

Target a single file directly with `node --test`:

```sh
node --test tests/codegen/tast/enum-regions.mjs
node --test tests/codegen/codegen/array-loops.mjs
node --test tests/codegen/phppass/prop-promote.mjs
node --test tests/codegen/printer/exact-arity.mjs
node --test tests/codegen/cli/cache-cli.mjs
node --test tests/codegen/ffi/missing-ffi.mjs
```

These suites verify the PHP code generator, optimization passes, printer, CLI
driver, and FFI boundaries. Performance benchmarks live in `altbak.pub`, and
imported PureScript compiler passing fixtures run through `npm run test:passing`.

## Families

| Directory | Responsibility |
| --- | --- |
| [tast/](tast/) | Typed CoreFn (`TastPass.*`) analysis and transformation passes, plus shared pass protocol guards. |
| [codegen/](codegen/) | TAST-to-PHP AST lowerings (`CodeGen.*`), loop/array/effect/string/STArray intrinsics, TCO registers, and representation choices. |
| [phppass/](phppass/) | PHP AST optimization passes (`PhpPass.*`): branch cleanup, tail inlining, property/induction promotion, ownership, CAFs, and cursor passes. |
| [printer/](printer/) | `PhpAst` traversal, metrics, free variables, exact-arity wrappers, unary callables/operators, linearity, and `fast-check` property suites. |
| [cli/](cli/) | CLI flags, module cache, output lifecycle, file emission, diagnostics, build profiles, budgets, rewrite limits, and runner controls. |
| [ffi/](ffi/) | Foreign value adaptation, idiomatic and legacy FFI contracts, export validation, missing exports, runtime preamble, and sibling `phpurs-*` FFI helpers. |

Suites in one family may also exercise downstream lowering or execute generated
PHP; the folder reflects the primary compiler stage under test. The
`test:codegen` npm script discovers every `.mjs` file across all six families.

## Shared Fixtures and Conventions

- `fixtures/cli.mjs`: `resolveCliBin`, `spawnCli`, `temporaryRoot`, `runPhp`,
  `snapshotFiles`, and `snapshotText` for CLI and file-emission tests.
- `fixtures/cache-inputs.mjs`: minimal typed CoreFn builders (`corefn`,
  `writeFixture`) for module-cache and CLI driver tests.
- `fixtures/cache-cli-driver.mjs` and `fixtures/cache-cli-probe.mjs`: shared
  probed CLI cache harness used by `cli/cache-cli.mjs` and
  `cli/output-lifecycle.mjs`.
- `fixtures/module-cache-driver.mjs`: module-cache worker driver for
  `cli/module-cache.mjs`.
- `fixtures/purmeta-profile-probe.mjs`: ESM `--import` hook that records
  `.purmeta` reads for `cli/purmeta-profile.mjs`.
- `fixtures/runtime.mjs`: `withRuntime`, `moduleBlock`, `stripPhpModuleWrapper`,
  `execPhpCode`, and `execPhpWithRuntime` to wrap and execute printed PHP with
  OPcache CLI and Xdebug disabled.
- `fixtures/tast-builders.mjs`: shared TAST/CoreFn builders (`v`, `loc`, `lit`,
  `app`, `abs`, `ctor`, `productCtor`, `prop`, `isTag`, `branch`, `let_`,
  `letRec`, `ebind`, `epure`, `ordCtor`, primitive operators), `makeModule` /
  `render`, standard library ADT and `CodeUnits` stubs, and PHP execution
  helpers (`runPhp`, `runPhpWithStubs`).
- `fixtures/php-ast-builders.mjs`: shared `PhpAst` constructors, declaration
  builders, `makePhpFile`, `printPhp`, and `closedAdtMap` used by `phppass/`
  and `printer/` tests.
- CLI tests invoke `bin/phpurs.js` by default; set `PHPURS_TEST_CLI` to verify
  another executable exposing the same interface (such as `bin/phpurs-native`).
  Probed `--import` tests automatically require the JS CLI (`bin/phpurs.js`).
- Correctness tests always execute PHP with OPcache CLI disabled
  (`-d opcache.enable_cli=0`) via `execPhpCode` / `runPhp`.
- Every test cleans up temporary directories via `temporaryRoot`, `t.after`, or
  `finally`.
- Most tests run strictly against local compiled `output/`. A small subset
  (`tast/array-callbacks.mjs`, `tast/callback-specialization.mjs`,
  `phppass/string-regex-cursor.mjs`, and `ffi/sibling-runtime-helpers.mjs`)
  reads sibling `../phpurs-*` FFI sources directly to verify real library
  contracts.
- Failure messages name the fixture and contract under test; avoid implicit
  expectations on directory order or wall-clock timing.

All `.mjs` scripts here and under `examples/` are formatted as part of
`npm run format` and checked by `npm run format:check`.

## Properties, Coverage, and Smoke Tests

- `printer/properties.mjs`: five `fast-check` suites covering
  `children`/`mapChildren` identity, free-variable monotonicity, rename
  composition, cache-key determinism/sensitivity, and printer invariants (no
  error markers, balanced delimiters).
- `npm run test:coverage`: runs `c8` over `output/Phpurs.*` with text and JSON
  summaries (non-blocking in CI; 70% statement target on core modules).
- `npm run test:tast-smoke`: compiles and executes a smoke fixture against the
  TAST fork and sibling `phpurs-*` packages, skipping cleanly when absent.

## Pass and Lowering Contracts

Each pass has a dedicated test suite covering its proof or pattern match,
generated PHP invariants, runtime semantics, and fallback guards. The golden
corpus (`tests/golden/`) freezes printed output for representative cases,
`tast/pass-protocol.mjs` covers shared pass guards and traversal, and
`printer/ast-traversal.mjs` verifies traversal across every `PhpExpr`
constructor.

### TAST Passes (`tast/`)

| Pass | Contracts covered | Test |
| --- | --- | --- |
| `PassProtocol` | size guards, private name freshness, traversal, scan budget | `tast/pass-protocol.mjs` |
| `PartialBindings` | producer grammar, scalar callback, idempotence, budgets | `tast/partial-bindings.mjs` |
| `ThunkFusion` | literal/captured seeds, lexical scope, evaluation order, negative guard, budgets | `tast/thunk-fusion.mjs` |
| `StateFusion` | layout, helpers, projections, refusals, numeric comparisons, budgets | `tast/state-fusion.mjs` |
| `CallbackSpecialization` | fold shape, native callback, arity, public contracts, budgets | `tast/callback-specialization.mjs` |
| `ArrayCallbacks` | source contracts, folds/filters, order, fallbacks, budgets | `tast/array-callbacks.mjs` |
| `CountedEndoFusion` | `maxSafeInput` bounds, add/mul/alias/non-linear idempotence, soundness refusals | `tast/counted-endo-fusion.mjs` |
| `ListFusion` | `List` map/filter/fold fusion, `ArrayRange` fusion, escaping fallbacks | `tast/list-fusion.mjs` |
| `EnumRegions` | region proof, refusals, scalar/nullable layouts, budgets | `tast/enum-regions.mjs`, golden `adt` |
| `Simplify` | Branch-App commutation, record/ctor scalarization, `composeImpl` eta, `Effects`/`Hoist`, `Data.Lazy` guards, `idEither`, `PartialHof`, `ChurchBranch`, `RecordBuilder`, saturated `LetRec` uncurrying | `tast/simplify.mjs`, `tast/static-spec-and-church.mjs` |
| `Simplify.Ord` | `OrdDeforest` (curried, uncurried, negated, chained) and `Trichotomy` `compare` rewriting | `tast/simplify-ord.mjs` |
| `StaticSpec` | Recursive worker specialization on static records/closures, binder freshness, and beta-capture avoidance | `tast/static-spec-and-church.mjs` |
| `LetRecLift` | mutual local `LetRec`, `UncurriedAbs` `LetRec`, and `EtaExpand` lifting | `tast/let-rec-lift.mjs` |
| `GenericDeforest` | `Data.Generic.Rep` elimination for `genericEq`, `genericCompare` (numeric-string parity), and `genericShow` | `tast/generic-deforest.mjs` |

### CodeGen Lowerings (`codegen/`)

| Lowering | Contracts covered | Test |
| --- | --- | --- |
| `ArrayLoops` | map/filter/fold fusion, `composeImpl` indexed folds, `enumFromTo`, `Eq`, `FoldScalar`, `arrayBind`, sparse/iterator parity | `codegen/array-loops.mjs` |
| `ArrayLoops.Sort` | `sortWith`, `sortBy`, and `nub` lowerings, comparator specialization, stability | `codegen/array-sort-nub.mjs` |
| `ArrayLoops.Unfold` | `unfoldr`, `traverse`, `for` direct loops and global direct calls | `codegen/array-unfold-traverse.mjs` |
| `EffectLoops` | `Effect.forE`, `monadRecEffect.tailRecM`, `FoldM.translateTraverseEffect`, Branch-of-Abs Effect-TCO, `Effect.Exception` | `codegen/effect-loops.mjs` |
| `PureLoops` | `tailRec` and `tailRecM` (`Either`/`Maybe`), parallel record scalarization, escaping-state fallback | `codegen/pure-loops.mjs` |
| `STArray` | `Data.Array.ST` intrinsics, `EffectBind` `Maybe` deforestation, non-null `??` coalesce, local unboxing | `codegen/st-array-intrinsics.mjs` |
| `Strings` | `Data.String.{CodePoints, CodeUnits, Common, Regex}` intrinsics, `length (split ...)` fusion, `singleton`, ASCII fast paths | `codegen/string-intrinsics.mjs` |
| `Intrinsics` | `Number`/`Enum`/`Lazy`/`STArray`/`UncurriedFn` lowering, bounded vs unbounded int32 multiply, lambda shadowing, fast currying wrappers | `codegen/intrinsics-and-printer.mjs` |
| Core CodeGen | branch slots, effect results, nullary singletons, operand accumulator, pipeline, record-update fusion, recursive initialization, `Ref` primitives, direct TCO staging | `codegen/{branch-slots,effect-results,nullary-constructors,operand-accumulator,pipeline,record-update-fusion,recursive-initialization,references,tco-direct}.mjs` |

### PHP Passes (`phppass/`)

| Pass | Contracts covered | Test |
| --- | --- | --- |
| `BranchClean` | dead labels, constant folds, `AdtDispatch`, multi-assignment tail-branch slots | `phppass/branch-clean.mjs` |
| `BranchClean` (refine & TCO) | `Refine` invalidation, `TcoTemps`, `SnocCow`, `CopyCompact`, `PhpMatch` arm rewriting | `phppass/branch-clean-refine-tco.mjs` |
| `TailInline` | evaluation order, scopes, joins, arities, `Refine` interaction, budgets | `phppass/tail-inline.mjs` |
| `EffectDirect` | direct `Effect` thunk unboxing and closure avoidance | `phppass/effect-direct.mjs` |
| `NullableConstructors` | layout selection, nested empties, public uses, depth/width budgets | `phppass/nullable-constructors.mjs` |
| `CopyCleanup` | `pureResult` allowlist, supported children, depth/width budgets, opacity | `phppass/copy-cleanup.mjs` |
| `ArrayRefs` | call sites, aliases, mutations, TCO, fixpoint ownership | `phppass/array-refs.mjs`, `phppass/array-refs-ownership.mjs` |
| `CompactLoops` | capture convergence, raw PHP fallback, budgets | `phppass/compact-loops.mjs` |
| `HoistCafs` | closed dictionary prefix static hoisting, 0-arg `Effect` thunk exclusion, global CAF slots | `phppass/hoist-cafs.mjs` |
| `PropPromote` | property promotion, `LicmProps`, `PeelLicm`, and `LicmAdt` hoisting | `phppass/prop-promote.mjs` |
| `ScalarInduction` | scalar induction variable rewriting and `FilteredSeries` loops | `phppass/scalar-induction.mjs` |
| `StArrayHoist` | STArray length/reference hoisting inside loops | `phppass/st-array-hoist.mjs` |
| `TcoRecordOpt` | unique-ownership single-clone, cross-field swap staging, caller record immutability | `phppass/tco-record-opt.mjs` |
| `OrdSpec` | primitive comparator specialization, `OrdPair`, wrapper dispatch, numeric-string parity, custom `Ord` fallback | `phppass/ord-spec.mjs` |
| `ReturnUnbox` | recursive product return unboxing with CAF base-case stripping, escaping boxed fallback | `phppass/return-unbox.mjs` |
| `StringCursor` | ASCII cursor fast-path, `AsciiIndex`, UTF-16 fallback, negative/over-length drop clamping, devirtualized `countPrefix` | `phppass/string-cursor.mjs` |
| `RegexCursor` | `RegexCursor` loop hoisting and `StringCursor` interaction | `phppass/string-regex-cursor.mjs` |
