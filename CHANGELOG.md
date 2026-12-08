# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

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
    `ST`/`Lazy`/`Object`/`Ord`/`Traversable` lowering — reaching **192.99 ms**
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
