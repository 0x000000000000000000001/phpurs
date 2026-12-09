# Documentation

Entry points for building, changing and operating the PHP backend. `README.md`
is the project overview; historical optimization and audit reports live under
[`audit/`](../audit/README.md).

## Getting started

- [README](../README.md) — overview, installation, performance, and idiomatic FFI.
- [Quickstart](quickstart.md) — install `phpurs`, run `phpurs init`, add libraries and Composer.
- [CLI reference](cli.md) — commands, flags, environment variables, and exit codes.
- [Nix guide](nix.md) — reproducible flake build, development shell, and `purs-tast` notes.
- [Examples](../examples/README.md) — runnable `hello-world`, `hello-ffi`, and `task-list-api` projects.
- [Deployment models](deployment.md) — Amp/Revolt async workers, PHP-FPM, FrankenPHP worker mode, and OPcache JIT.
- [Migration guide](migration.md) — port a JavaScript PureScript app or legacy `$exports` FFI.
- [Limitations](limitations.md) — PHP runtime requirements, JIT, memory limits, and FFI boundaries.
- [Troubleshooting](troubleshooting.md) — common errors and fixes.
- [Quality record](quality.md) — verification gates, `146/146` benchmark baseline, compilation timings, and real-world validation.
- [Publication scope](publication-scope.md) — SemVer `1.x` compatibility policy, stable vs internal surfaces, and supported platforms.
- [Benchmark protocol](benchmark-protocol.md) — M4 Pro 3-process measurement rules and CI 2-layer benchmark guardrails.
- [Release procedure](release.md) — release checklist, multi-OS GitHub Release & npm publication, and rollback policy.

## Maintainer guides

- [Development](development.md) — build, tests, CI, cleaning and refactor rules.
- [Contributing](../CONTRIBUTING.md) — setup and recipes.
- [Conventions](conventions.md) — sizes, names, budgets, tests, docs and commits.
- [Libraries](libraries.md) — building and testing the sibling `phpurs-*` packages.
- [Tools](../tools/README.md) — build, check, docs, and test scripts.

## Architecture

- [Backend architecture](architecture.md) — pipeline, outputs, cache and invariants.
- [Compiler](compiler.md) — hub for the compiler contracts.
- [Pipeline and passes](compiler/pipeline.md) — roles, architecture, pass order.
- [Pass cards](compiler/passes.md) — proof, budgets, fallback and test per pass.
- [Lowering](compiler/lowering.md) — expression translation and AST traversal.
- [Printing](compiler/printing.md) — expression, declaration and module printing.
- [Emission](compiler/emission.md) — entrypoints, owned outputs and aliases.
- [Diagnostics](compiler/diagnostics.md) — missing foreign exports and build errors.
- [Source map](compiler/source-map.md) — generated module-to-responsibility map.

## Operations

- [Module cache](cache.md) — keys, persisted state and output lifecycle.
- [Build profile](build-profile.md) — phase spans and JSON output.
- [Purmeta profile](purmeta-profile.md) — PBO cache diagnostics.
- [Purmeta storage](purmeta-storage.md) — `.purmeta` format and invalidation.
- [Optimizer diagnostics](optimizer-diagnostics.md) — rewrite limits, progress and failing modules.

## FFI and decisions

- [Writing Idiomatic PHP FFI](ffi-idiomatic.md) — ordinary PHP functions, `Effect`, `EffectFnAff`, `Cancellation`, callbacks, and `\phpurs_*` helpers.
- [PHP runtime ABI](ffi-contract.md) — runtime helpers, legacy `$exports` fragments, representations and effects.
- [Compiler FFI boundaries](ffi-boundaries.md) — system access and host primitives.
- [Decision records](decisions/README.md) — ADR-001 to ADR-007.

## Tests and history

- [Codegen tests](../tests/codegen/README.md) — families, helpers and pass contracts.
- [Golden corpus](../tests/golden/README.md) — byte-for-byte PHP output.
- [Audit index](../audit/README.md) — historical measurements.
- [Changelog](../CHANGELOG.md) — unreleased changes.
