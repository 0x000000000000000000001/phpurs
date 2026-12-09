# Development

## Compiler hosts

Both hosts embed `mu`, `purescript-backend-optimizer` (PBO), and typed PHP 8.4+
code generation, producing byte-for-byte identical PHP output. The `bin/phpurs`
launcher selects `bin/phpurs-native` when available; set `PHPURS_JS=1` to force
the Node.js host.

```sh
npm ci                 # install dependencies and build bin/phpurs.js
npm run build          # rebuild the Node.js host (spago build + tools/build/bundle.mjs)
npm run build:native   # build bin/phpurs-native with gopurs and Go
```

- **Node.js host (`bin/phpurs.js`)**: `spago build` compiles `src/` with the
  checkout's npm `purs`, then `tools/build/bundle.mjs` bundles `output/Main/index.js`
  with esbuild, embedding the toolchain fingerprint and enabling the module cache.
  The Nix flake builds this host via `nix build .#default` and exposes dev tools
  via `nix develop`.
- **Native Go host (`bin/phpurs-native`)**: `tools/build/build-native.sh` compiles
  `mu`, PBO, and `phpurs` via `gopurs` and Go into a standalone executable with
  parallel worker pools (`Phpurs.Build.Parallel`). It locates `gopurs` at
  `../../gopurs/gopurs/bin/gopurs` and Go support libraries under `../../gopurs`
  by default (override with `GOPURS_BIN`, `GOPURS_LIBRARY_ROOT`, or
  `PHPURS_SPAGO_CACHE`; run `tools/build/build-native.sh --help` for all flags).
- Both binaries are git-ignored and rebuilt on demand.

Application input mode (`--spago`, `--sources`, or `--from-corefn`) is
independent of the compiler host; see
[compiler hosts and application inputs](compiler/pipeline.md#compiler-hosts-and-application-inputs).

## Directory layout

```text
src/
  Main.purs, Main.{js,go}      # CLI entry point and host bindings
  Main/                        # Options, Inputs, Selection, Prepare, Generate, Outputs, Init, Watch
  Phpurs/
    Budget.purs                # Shared numeric safety valves (leaf)
    RuntimeNames.purs          # Canonical \phpurs_* identifiers (leaf)
    PhpAst/                    # PHP AST, Traversal, FreeVars, Metrics, Names
    Frontend/                  # Embedded mu bridge, MuHost, SpagoSources
    Foreign/                   # Idiomatic & legacy FFI, PhpScan, SHA-256 contracts
    TastPass/                  # 9 TAST passes + Protocol + Common helpers
    CodeGen/                   # Pipeline, Bindings, Declarations, Expr, Intrinsics, Loops, Tco, Types
    PhpPass/                   # 10 PHP AST optimization passes
    Printer/                   # Decl, DeclExact, Expr, Curry, Support, EntryPoint, Runtime, RuntimeFfi
    Build/                     # Cache, CacheKey, ModuleCache, OutputManifest, ComposerMerge, Parallel, Profile, Watch
tools/
  build/                       # bundle.mjs, build-native.sh, fetch-native-deps.mjs, clean.mjs
  check/                       # check-conventions, check-docs, check-shell, check-toolchain, check-output-identity, check-commit-msg
  docs/                        # docs-source-map.mjs, sync-docs.mjs, gen-readme-charts.mjs
  test/                        # run-passing, run-library-tests, ci-benchmark-guard, release-smoke, format-packages
tests/
  codegen/{direct,cli,ffi}/    # Direct pass/AST, CLI/cache, and FFI suites
  golden/                      # Byte-for-byte printed PHP snapshots
  passing/                     # Upstream PureScript passing fixtures
  tast/                        # TAST compiler-fork smoke test
```

See [`tools/README.md`](../tools/README.md) and
[`docs/compiler/source-map.md`](compiler/source-map.md) for full inventories.

## Source toolchain

`spago.yaml` resolves shared local sources from
`../../purescript-backend-optimizer` and `../../mu`. Expected paths and pinned
Git revisions live in `tools/check/toolchain.json`.

- Run `npm run check:toolchain` to verify checkouts, `spago.yaml`,
  `bootstrap-sources.json`, and `flake.lock`.
- Run `./bin/setup` to clone missing checkouts at their pinned revisions without
  modifying existing directories.
- Override local checkouts during experiments via `PHPURS_PBO_DIR` and
  `PHPURS_MU_DIR`.

## Formatting and checked conventions

```sh
npm run format            # apply purs-tidy and Prettier
npm run format:check      # check without modifying
npm run check:conventions # headers, sizes, layer imports, budgets, PhpRaw
```

Formatter versions are pinned in `package.json`, with a 100-column target width
in `.tidyrc.json` and `.prettierrc.json`. Maintained scope covers
`src/**/*.{purs,js}`, `tests/**/*.mjs`, `tools/**/*.mjs`, root JSON files,
`spago.yaml`, and `.github/**/*.yml`.

`npm run check:conventions` enforces:

- a `-- |` header on every `.purs` module,
- max **400 lines** per module and **60 lines** per top-level declaration,
- **zero-debt baseline** in `tools/check/conventions-baseline.json` (no accepted
  size or header exemptions),
- no `PhpRaw ""` sentinels and no hard-coded budget literals (`>= 64`) outside
  `src/Phpurs/Budget.purs`, and
- strict layer dependency boundaries defined in `tools/check/conventions-rules.mjs`
  across the eight domain layers under `src/Phpurs/`.

See [conventions.md](conventions.md) and [decisions/](decisions/README.md).

## Tests

### Full local gate

```sh
npm run check  # format:check, conventions, source-map, docs, shell, build, golden, codegen
```

### Targeted and qualification suites

| Command | Scope |
| --- | --- |
| `npm run test:codegen` | All `tests/codegen/{direct,cli,ffi}/*.mjs` suites (serial Node test runner). |
| `npm run test:golden` | Byte-for-byte printed PHP snapshots (`npm run golden:update` to refresh). |
| `npm run test:passing` | Autonomous zero-`purs` runner over `tests/passing/*.purs` (Release/`--dev`, JIT, sharding). |
| `npm run test:libraries` | Sibling `phpurs-*` library suites in modular and bundle modes. |
| `npm run test:bench-guard` | Two-layer `altbak.pub` `AppAll` CI guardrail (143/143 oracles, profile & perf caps). |
| `npm run test:smoke` | End-to-end release smoke (`--version`, `install.sh`, `phpurs init`, idiomatic FFI, examples). |
| `npm run check:identity` | Byte-for-byte JS vs native host output comparison (`hosts`, `snapshot`, `compare`). |
| `npm run test:coverage` | `c8` statement coverage over `output/Phpurs.*`. |
| `npm run test:tast-smoke` | Real language fixture against the TAST `purs` fork (`PHPURS_TAST_PURS`). |

Run a single codegen test file directly:

```sh
node --test tests/codegen/direct/<file>.mjs
node --test tests/codegen/cli/<file>.mjs
node --test tests/codegen/ffi/<file>.mjs
```

CLI tests invoke `bin/phpurs.js` by default; set `PHPURS_TEST_CLI=bin/phpurs-native`
to run them against the native binary. Correctness tests disable CLI OPcache.
See [`tests/codegen/README.md`](../tests/codegen/README.md) and
[`tests/golden/README.md`](../tests/golden/README.md).

Legacy shell runners for TAST-fork fixtures and sibling packages:

```sh
./bin/test FunctionFFIBoundary   # targeted fixture against existing bundle
./bin/test -c                    # rebuild and run with cleared caches
./bin/modtest                    # sibling package suites via bin/test-package
```

See [libraries.md](libraries.md) for sibling `phpurs-*` test setup and
`npm run format:packages`.

## CI

`.github/workflows/check.yml` checks formatting, conventions, source map, docs,
version sync, shell scripts, toolchain pins, PR commit title, Node.js build,
golden snapshots, and codegen tests on Node 22 and PHP 8.4. Coverage, Nix,
native builds, passing fixtures, library suites, and benchmark guardrails run in
their dedicated workflows.

## Benchmarks

Benchmark harnesses and published baselines live in `altbak.pub`:

```sh
cd ../../altbak.pub-phpurs
bin/php/run -c          # rebuild + benchmark suite
bin/php/run --run-only  # rerun on existing output
```

Always compare measurements against the baselines in `altbak.pub/README.md` using
the [benchmark protocol](benchmark-protocol.md), and validate performance
guardrails with `npm run test:bench-guard`.

## Cleaning and generated outputs

```sh
npm run clean             # remove output/, .spago/, .purmeta/, bin/phpurs.js, local caches
npm run clean -- --dry-run
```

`output/`, `.spago/`, `.purmeta/`, caches, and both compiler binaries are
git-ignored. `.npmignore` excludes audits, tests, and scratch files from the npm
package. Historical audit reports live under `audit/` and are indexed in
[`audit/README.md`](../audit/README.md).

## Refactor rules

- Keep pure moves separate from algorithmic or output changes.
- Rebuild and run targeted tests after each extraction (`npm run test:codegen`).
- Verify byte-for-byte output identity (`--no-cache`, and JS == Native via
  `node tools/check/check-output-identity.mjs hosts`) whenever touching the
  generator or host FFI.
- Run `npm run docs:source-map` whenever adding, moving, or renaming a `.purs`
  module.
