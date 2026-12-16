# Working on the compiler

`phpurs` is written in PureScript and runs on two hosts, the native binary
(`bin/phpurs-native`, built with `purust` + Rust by default) and the Node.js
bundle (`bin/phpurs.js`), both embedding
`mu`, `purescript-backend-optimizer` (PBO), and typed PHP 8.4+ code generation.

This page is the navigation hub for compiler internals. Detailed contracts live
in `docs/compiler/`:

| Guide | Contents |
| --- | --- |
| [pipeline.md](compiler/pipeline.md) | Hosts, input selection, Release vs `--dev` modes, and exact pass order |
| [passes.md](compiler/passes.md) | Contract cards for all 12 TAST passes and 16 PHP AST passes |
| [lowering.md](compiler/lowering.md) | Expression translation, intrinsics, loops, deforestations, and AST analysis/traversal |
| [printing.md](compiler/printing.md) | Exact-arity bodies, currying, `!noncallable`, first-class callables, and runtime |
| [emission.md](compiler/emission.md) | Foreign module assembly, modular/bundle entrypoints, and arity precedence |
| [diagnostics.md](compiler/diagnostics.md) | Missing foreign exports, output lifecycle, cache planning, and purmeta budgets |
| [source-map.md](compiler/source-map.md) | Generated 10-layer map of every `.purs` module under `src/` |

Related references:

- [Backend architecture](architecture.md): high-level domain layers and invariants.
- [Compiler host FFI boundaries](ffi-boundaries.md): paired `.js`/`.go` host primitives.
- [Conventions](conventions.md): zero-debt size limits, layer rules, and budgets.
- [Development](development.md): toolchain setup, runners, and refactor rules.

## Build and run

```sh
npm run build            # build Node.js host (bin/phpurs.js)
npm run build:native     # build native Rust host (bin/phpurs-native)
npm run build:native:go  # build alternative native Go host
```

See [compiler hosts](development.md#compiler-hosts) for prerequisites and host
selection (`PHPURS_JS=1`), and
[compiler hosts and application inputs](compiler/pipeline.md#compiler-hosts-and-application-inputs)
for `--spago`, `--sources`, and `--from-corefn` rules.

## Verification workflow

Run the full local gate before opening a PR:

```sh
npm run check         # format, conventions, source-map, docs, shell, build, golden, codegen
```

Focused validation commands:

| Command | Scope |
| --- | --- |
| `npm run test:codegen` | TAST, CodeGen, PhpPass, Printer, CLI, and FFI suites (`tests/codegen/`). |
| `npm run test:golden` | Byte-for-byte printed PHP snapshots (`tests/golden/`). |
| `npm run test:passing` | Autonomous PureScript passing fixtures (Release and `--dev`, modular and bundle). |
| `npm run test:libraries` | Sibling `phpurs-*` library test suites. |
| `npm run test:bench-guard` | `altbak.pub` benchmark oracle, profile, and performance guardrail. |
| `npm run test:smoke` | End-to-end release smoke (`--version`, `init`, idiomatic FFI, examples). |
| `npm run check:identity` | Byte-for-byte parity between `bin/phpurs.js` and `bin/phpurs-native`. |
| `npm run test:tast-smoke` | TAST fork integration smoke test (requires `purs-tast`). |

See [`tests/codegen/README.md`](../tests/codegen/README.md) and
[`tests/golden/README.md`](../tests/golden/README.md) for test families, shared
fixtures, and adding new cases.

## Differential checks and benchmarks

For structural refactors that must preserve emitted PHP:

1. Capture a baseline snapshot of emitted PHP (`--no-cache`) for representative
   projects or `node tools/check/check-output-identity.mjs snapshot`.
2. Rebuild the compiler and regenerate into a clean output directory.
3. Compare relative file sets and raw bytes (`check-output-identity.mjs compare`),
   then run `npm run check`.

For behavior or optimization changes:

- Add a regression test under `tests/codegen/{tast,codegen,phppass,printer}/`,
  update `tests/golden/expected/` intentionally when printed output changes, and
  verify JS == Native host parity (`node tools/check/check-output-identity.mjs hosts`).
- Measure runtime and compilation impact against the published baselines in
  `altbak.pub/README.md` (see [benchmark protocol](benchmark-protocol.md) and
  the [rebuild measurement protocol](../audit/2026-10-01/build-scenarios/report.md)).
