# Documentation

Navigation hub for using, deploying, maintaining, and contributing to `phpurs`.
Start with [`README.md`](../README.md) for the project overview; historical
measurements and optimization studies live under [`audit/`](../audit/README.md).

## Getting started & user guides

- [README](../README.md): overview, installation, performance summary, and idiomatic PHP 8 FFI.
- [Quickstart](quickstart.md): install `phpurs`, run `phpurs init`, add PureScript libraries and Composer.
- [PureScript libraries (`phpurs-*`)](libraries.md): using `phpurs-*` ports in `spago.yaml`, copy-pasteable `extraPackages` catalog, and contributor testing.
- [CLI reference](cli.md): commands, flags, environment variables, and exit codes.
- [Examples](../examples/README.md): runnable `hello-world`, `hello-ffi`, `composer-ffi`, and `task-list-api` projects.
- [Migration guide](migration.md): port a JavaScript PureScript app or legacy `$exports` FFI.
- [Deployment models](deployment.md): Amp/Revolt async workers, PHP-FPM, FrankenPHP worker mode, and OPcache JIT.
- [Nix guide](nix.md): reproducible flake build, development shell, and `purs-tast` notes.
- [Limitations](limitations.md): PHP runtime requirements, JIT, memory limits, and FFI boundaries.
- [Troubleshooting](troubleshooting.md): common errors and fixes.

## FFI & PHP runtime

- [Writing idiomatic PHP FFI](ffi-idiomatic.md): ordinary PHP 8 functions, `Effect`, `EffectFnAff`, `Cancellation`, callbacks, and `\phpurs_*` helpers.
- [PHP runtime ABI](ffi-contract.md): versioned runtime helpers, legacy `$exports` fragments, representations, and effects.
- [Compiler host FFI boundaries](ffi-boundaries.md): paired `.js`/`.go` host primitives and error contracts.

## Compiler architecture & internals

- [Backend architecture](architecture.md): end-to-end pipeline, 10 architectural layers, parallel execution, and invariants.
- [Compiler guide](compiler.md): navigation hub for compiler contracts and verification workflows.
- [Pipeline, modes, and pass order](compiler/pipeline.md): hosts, input selection, Release vs `--dev`, and exact pass order.
- [Pass contract cards](compiler/passes.md): proofs, rewrites, budgets, fallbacks, and tests for all 12 TAST and 16 PHP AST passes.
- [Lowering and AST traversal](compiler/lowering.md): expression translation, intrinsics, loop lowering, deforestations, and `PhpAst.{Analysis,Traversal}`.
- [Printing and shared runtime](compiler/printing.md): exact-arity bodies, first-class callables, `!noncallable`, currying, and selective runtime emission.
- [File emission contracts](compiler/emission.md): foreign module assembly, entrypoints, and arity precedence.
- [Diagnostics and lifecycle](compiler/diagnostics.md): missing foreign exports, FFI lookup, output manifest, and cache planning.
- [Source map](compiler/source-map.md): auto-generated 10-layer map of every module under `src/`.

## Caching, profiling & diagnostics

- [Module cache](cache.md): content-addressed v1/v2 caches, persisted module state, and output ownership manifest.
- [Build profile](build-profile.md): `--profile-build` phase spans and JSON report schema.
- [Purmeta profile](purmeta-profile.md): `--profile-purmeta` PBO cache diagnostics and memory budgets.
- [Purmeta storage](purmeta-storage.md): `.purmeta` scratch format and invalidation rules.
- [Optimizer diagnostics](optimizer-diagnostics.md): `--verbose` AST-node counts and `--rewrite-limit`.

## Maintainers, quality & releases

- [Development](development.md): building JS and Go hosts, directory layout, runners, CI, and refactor rules.
- [Contributing](../CONTRIBUTING.md): local setup, common recipes, and pull request checklist.
- [Conventions](conventions.md): zero-debt baseline, layer boundaries, naming, budgets, tests, and commits.
- [Repository tooling](../tools/README.md): build, check, docs, and test scripts under `tools/`.
- [Decision records](decisions/README.md): architectural decision records (ADR-001 to ADR-007).
- [Quality record](quality.md): verification gates, benchmark baselines, compile timings, and real-world validation.
- [Publication scope](publication-scope.md): SemVer `1.x` compatibility policy, stable vs internal surfaces, and platforms.
- [Benchmark protocol](benchmark-protocol.md): measurement methodology and CI two-layer benchmark guardrails.
- [Release procedure](release.md): release checklist, multi-OS GitHub Release & npm publication, and rollback policy.

## Tests & history

- [Codegen tests](../tests/codegen/README.md): TAST, CodeGen, PhpPass, Printer, CLI, and FFI test families, shared fixtures, and pass coverage.
- [Golden corpus](../tests/golden/README.md): byte-for-byte printed PHP snapshots.
- [Passing runner manifest](../tests/runner/README.md): pinned Spago workspace manifest used by `test:passing` and `bin/test`.
- [Audit index](../audit/README.md): historical optimization and architecture reports.
- [Changelog](../CHANGELOG.md): release history and notable changes.
