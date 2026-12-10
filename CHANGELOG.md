# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [1.1.0] - 2026-12-10

### Added

- **Compile-time PHP FFI diagnostics (`MissingPhpFfiModule`, `MissingPhpFfiExport`):**
  - Reports missing `.php` FFI files and missing top-level exports in idiomatic `.php` files during compilation (with a grouped `phpurs-<pkg>` port hint whenever a Spago package ships `.js` FFI without `.php`).
  - Integrates with `--strict` (fails the build on uncensored FFI warnings) and `--censor-codes` while preserving demand-driven runtime semantics by default.
- **Friendly missing-project guidance:** running `phpurs` in a directory without `spago.yaml`, `--sources`, or pre-generated `output/` now points directly to `phpurs init <dir>` and `phpurs --help`.
- **General optimization pipeline (`Waves 13-25`, `146/146 Stable`):**
  - **Runtime (`altbak.pub`, PHP 8.5 JIT):** `215.60 ms` total (`0.67× /JS`, `G/JS = 0.46×`, `8.73× /C`, `1.48×` faster than hand-written imperative PHP and `10.2×` faster than hand-written FP PHP across all 146 benchmarks).
  - **Native compilation speed:** 5x to 9x faster cold native compilation via linear PHP printing, String/STArray intrinsics, and compiler pipeline cleanup.

### Changed

- **Concise default CLI output:** internal sub-phase timings (`mu:`, `mu frontend:`, `prepare:`, `optimize + emit:`, `finalize:`) are now shown under `--verbose`, `--profile-build`, or when a phase fails, leaving a single concise `[phpurs] backend total` line by default.
- **Native Go host cache reporting:** skips no-op persistent cache key planning and stops printing misleading `cache: 0 hits, N misses, 0 stores` lines outside `--watch`.
- **Clean layered codebase & docs:** decomposed compiler modules and tests into clean domain layers, clarified optional Spago/Node.js prerequisite in `docs/quickstart.md`, and synchronized README/docs with `v1.1.0`.

## [1.0.0] - 2026-12-09

First production-ready `1.0.0` release of `phpurs` under Semantic Versioning 2.0.0.

### Added

- **Fast development workflow (`--dev`, `--release`, `--watch`, `-q`/`--quiet`):**
  - `--dev` skips heavy optimization passes in PBO and PHP codegen for fast edit-compile-run loops (isolated cache keys from `--release`).
  - `--watch` runs a foreground file watcher on both Node.js and the native Go binary with an in-RAM `ModuleState` cache for millisecond incremental rebuilds and clean `SIGINT`/`SIGTERM` exit.
  - `-q`/`--quiet` suppresses informational timing logs while preserving diagnostics.
- **Complete runnable HTTP + SQLite example & production PHP guide:**
  - `examples/task-list-api`: zero-Spago-dep HTTP JSON API backed by PHP 8 PDO SQLite (WAL mode, prepared statements), idiomatic PHP 8 FFI, graceful `SIGINT`/`SIGTERM` shutdown, and end-to-end tests (`modular + JIT`, `bundle-only + JIT`, `--dev`).
  - `docs/deployment.md` covering Amp/Revolt long-running workers, PHP-FPM shared-nothing, FrankenPHP/RoadRunner worker mode, OPcache JIT, and worker-hygiene regression tests (`tests/codegen/ffi/prod-runtime-models.mjs`).
- **Full qualification & CI benchmark guardrails:**
  - Autonomous zero-`purs` passing-fixtures runner (`tools/run-passing.mjs`, **319/319** active fixtures across Release modular + bundle + JIT and `--dev`, sharded across 4 CI jobs).
  - Byte-for-byte JS host == Native Go host output identity verifier (`tools/check-output-identity.mjs`) wired into CI and multi-OS release gates.
  - Pinned toolchain & library manifest (`bootstrap-sources.json` pinning `purs-tast`, `pbo`, `mu`, `gopurs 1.3.0`, `altbak.pub`, and 33 public `phpurs-*` libraries), parallel fetcher (`tools/fetch-phpurs-libs.mjs`), and sibling library test runner (`tools/run-library-tests.mjs`, 11/11 suites).
  - Two-layer CI benchmark & compile-time guardrail (`tools/ci-benchmark-guard.mjs`) running `altbak.pub` `AppAll` (**143/143** exact oracles, `--profile-build` deterministic invariants, structural codegen sentinels, and runner-calibrated compile/runtime anti-explosion ceilings with GitHub Step Summaries).
  - `1.0` governance & reproducibility docs (`docs/publication-scope.md`, `docs/release.md`, `docs/benchmark-protocol.md`, `docs/nix.md`) and version-sync checker (`tools/sync-docs.mjs`).
- **Full `146/146` benchmark coverage & cold compilation benchmarks (`altbak.pub`):**
  - Published **106/106 Stable (`191.18 ms`, `0.76× /JS`, `G/JS = 0.93×`, `8.19× /C`, `1.70×` faster than hand-written imperative PHP)** + **40/40 WIP macros (`226.67 ms`)** = **146/146 validated (`417.85 ms`, `1.30× /JS`)**.
  - Published 12-project cold end-to-end compilation benchmarks (`phpurs` JS vs Native Go Release vs Native Go `--dev`: `0.50×` median /JS in Release, `0.44×` median /JS in `--dev`, 1,075 emitted files verified byte-exact).

### Fixed

- **Foreign-returned multi-argument callbacks & dual-ABI closure identity:** added `phpurs_adapt_fn` (with `WeakMap` cache and static expected arity) so foreign-returned curried or uncurried PHP closures satisfy `phpurs`'s dual curried/multi-arg ABI while preserving exact `===` closure identity and zero wrapper overhead for dual-ABI closures such as `Data.Ord.ordIntImpl`.
- **Deterministic JSON serialization on native Go host:** switched `ComposerMerge.go` and `OutputManifest.go` to typed Go structs so `output/composer.json` and `output/.phpurs-outputs.json` match the JS host byte-for-byte.

## [0.1.1] - 2026-12-08

### Changed

- **Zero-dependency npm package:** moved build-only tools (`esbuild`,
  `purs-backend-es`) to `devDependencies` and pointed `package.json` `"bin"`
  directly at the standalone `bin/phpurs.js` executable (cross-platform, zero
  stderr fallback noise, 0 transitive npm dependencies).

## [0.1.0] - 2026-12-08

First official public release of `phpurs`, compiling PureScript to typed PHP 8.4+
from a standalone native binary with zero Node.js and zero `purs`.

### Added

- **Standalone distribution & CLI UX:**
  - `install.sh` one-line installer with automatic SHA-256 checksum verification
    for `darwin-arm64`, `linux-amd64`, and `linux-arm64`.
  - `phpurs init [dir] [--force]` to scaffold a zero-dependency runnable
    PureScript + PHP 8 project.
  - `-v`, `-V`, `--version` flags synchronized with `package.json`.
  - Cross-compilation support in `tools/build-native.sh` (`--target`, `--output`)
    and `tools/release-smoke.mjs` end-to-end verification.
  - Multi-OS release workflow (`.github/workflows/release.yml`) and expanded CI
    matrix (`PHP 8.4` + `PHP 8.5`, Linux + macOS arm64).
- **Idiomatic PHP 8 FFI:**
  - Write ordinary `.php` files with `declare(strict_types=1);`, `namespace`,
    `use` imports, `function`/`const`, and zero `$exports[...]` boilerplate
    (100% backwards-compatible with legacy `$exports` fragments).
  - Automatic wrappers for pure functions, constants, lazy `Effect`, uncurried
    `EffectFn1..10` / `Fn0..10`, and `EffectFnAff` on Revolt Fibers with static
    cancellation dispatch (zero runtime reflection).
  - Automatic leading `Amp\Cancellation` or `\PhpursCancelToken` injection wired
    into `Aff` cancellation, automatic `Effect` callback execution, recursive
    associative `array → Record` adaptation, and `#[\PhpursExport('...')]` for
    PHP reserved keywords.
  - Standalone runtime primitives in `runtime.php` (`\PhpursCancelToken`,
    `\phpurs_aff*`, `\phpurs_effect`, `\phpurs_spawn`, `\phpurs_just*`,
    `\phpurs_from_nullable`, `\phpurs_left`/`\phpurs_right`).
- **Autonomous native compiler & embedded `mu` frontend:**
  - Single native executable (`bin/phpurs-native` via `npm run build:native`)
    embedding `mu`, `purescript-backend-optimizer`, and typed PHP 8 codegen
    (`--spago`, `--spago-test`, `--sources`, `--from-corefn`, `--emit-tcorefn`,
    `--bundle`, `--bundle-only`, `--autoload-path`, `--json-errors`).
- **General optimization pipeline (`106/106 Stable`, `0.77×` vs `purs` JS):**
  - `PureLoops` (`tailRec` / `tailRecM` for `Either`, `Maybe`, `Identity`
    lowered to flat `goto` loops with non-escaping record state scalarization).
  - `ArrayLoops` & `Data.List` single-pass loops and pipeline deforestation
    (`map`/`filter`/`foldl`/`foldr`/`zipWith`/`unzip`/`mapMaybe`/`any`/`all`).
  - Zero-cost `public const TAG` ADT representation, unboxed typed PHP loops,
    nullable constructors, record-update fusion, fast-path string/regex/array/
    `ST`/`Lazy`/`Object`/`Ord`/`Traversable` lowering, reaching **192.99 ms**
    (`0.77×` /JS, `0.91×` G/JS, `8.27×` /C, **1.68×** faster than hand-written
    imperative PHP).
- **Documentation, examples & governance:**
  - Runnable `examples/hello-world` and `examples/hello-ffi`.
  - Complete user guides (`docs/quickstart.md`, `docs/cli.md`,
    `docs/ffi-idiomatic.md`, `docs/migration.md`, `docs/limitations.md`,
    `docs/troubleshooting.md`, `docs/quality.md`) and refreshed Wave 12 charts.
  - `SECURITY.md`, `CODE_OF_CONDUCT.md`, `NOTICE`, and `THIRD_PARTY_NOTICES.md`.
- **Verification & code quality infrastructure:**
  - Golden PHP corpus (`tests/golden/`, 13 snapshots), 192+ codegen/FFI/CLI
    tests, architecture conventions checker, source-map sync, docs link/anchor
    checker, and shell script lint.
