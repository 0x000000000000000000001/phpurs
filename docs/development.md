# Development

## Compiler hosts

Both hosts embed mu, the optimizer and the PHP generator. The launcher
`bin/phpurs` uses `bin/phpurs-native` when available; `PHPURS_JS=1` selects
the Node.js host explicitly.

```sh
npm ci                 # install dependencies and build bin/phpurs.js
npm run build          # rebuild the Node.js host
npm run build:native   # build bin/phpurs-native with gopurs and Go
```

The JavaScript build runs `spago build` with the npm compiler, then
`tools/build/bundle.mjs` embeds the toolchain identity and enables the module cache.
Both compiler binaries are ignored by Git and rebuilt on demand.
The Nix flake builds the Node.js host with `nix build .#default` and provides
its development tools through `nix develop`.

The native build needs a current gopurs executable, Go, the `gopurs-*` library
checkouts and the registry dependencies in `.spago`. By default it finds
gopurs at `../../gopurs/gopurs/bin/gopurs`, its libraries under `../../gopurs`,
and the shared source dependencies below. `tools/build/build-native.sh --help`
lists build flags; `GOPURS_BIN`, `GOPURS_LIBRARY_ROOT` and
`PHPURS_SPAGO_CACHE` override those locations. The native build compiles
sources in memory through mu and does not invoke Node.js or `purs`.

Application compilation is independent of the host choice. Both hosts can
compile sources with mu (`--spago` or `--sources`) or consume existing TAST
(`--from-corefn`). The latter requires application output from the
TAST-capable PureScript fork; the npm compiler is only for building phpurs.
See [compiler inputs](compiler/pipeline.md#compiler-hosts-and-application-inputs).

The benchmark runner `altbak.pub-phpurs/bin/php/run -c` also uses
`tools/build/bundle.mjs` after its `spago build` pinned to the host compiler.

## Source toolchain

`spago.yaml` resolves the shared source dependencies from
`../../purescript-backend-optimizer` and `../../mu`. Their repository paths
and expected revisions live in `tools/check/toolchain.json`.
`npm run check:toolchain` checks both checkouts and their paths in
`spago.yaml`. `./bin/setup` clones missing checkouts at the
pinned revisions and leaves existing checkouts in place.

The native build uses the same source directories by default. Use
`PHPURS_PBO_DIR` or `PHPURS_MU_DIR` to select another checkout for a targeted
experiment; record those revisions when comparing results.

## CI

`.github/workflows/check.yml` checks formatting, conventions, the source map,
docs, shell scripts, the JavaScript build, golden files and codegen tests.
It recreates the local layout with `phpurs/phpurs`,
`purescript-backend-optimizer` and `mu` under the workspace, installs Node 22
and PHP 8.4, and verifies both source revisions and the PR title. npm and
Spago caches are shared between runs. Coverage, Nix and the TAST smoke test
are separate non-blocking checks; the smoke test skips when the fork is
unavailable.

## Formatting and organization

```sh
npm run format        # apply purs-tidy and Prettier
npm run format:check  # check without modifying
```

Versions are pinned in `package.json`. `.editorconfig` fixes line endings and
indentation; `.tidyrc.json` and `.prettierrc.json` carry the formatter options,
including a 100-column target width.

The scope is the code maintained here: `src/**/*.purs`, `src/**/*.js`,
`tests/**/*.mjs`, `tools/**/*.mjs`, the root JSON files and `spago.yaml`. Keep the
fixtures imported from `tests/passing` and the historical audits in their
original form.

- Put each PureScript module at its name (`Phpurs.X` in `src/Phpurs/X.purs`) and
  its JavaScript FFI next to it.
- Name functions after their role and extract steps with a distinct
  responsibility, without adding a facade or an unused abstraction.
- Keep public contracts and invariants near the code that applies them; update
  documentation links when moving a module.

## Checked conventions

`npm run check:conventions` checks the rules the compiler and the formatters do
not cover: one `-- |` header per module, maximum module size (400 lines) and
declaration size (60 lines), no `PhpRaw ""`, and the allowed dependency
direction between layers (`PhpAst`, `Optimize`, `ArrayRefs`, `Printer`,
`CodeGen`, `Main`).

Accepted debt lives in `tools/check/conventions-baseline.json`: an entry allows the
current size, and any growth fails. After reducing debt, run
`npm run conventions:update` and review the diff.

The detailed rules (sizes, names, `PhpRaw`, budgets, tests, commits) are in
[conventions.md](conventions.md); structural decisions are in
[decisions/](decisions/README.md).

## Tests

Full verification, with a fresh build:

```sh
npm run check  # format:check, conventions, source map, docs, shell, build, golden, tests
```

After an up-to-date build, `npm run test:codegen` reruns only the tests.

The golden corpus freezes the printed PHP of representative cases:

```sh
npm run test:golden    # compare byte for byte
npm run golden:update  # rewrite expected/ after an intentional change
```

An intentional output change updates `tests/golden/expected/` in the same PR;
the diff is reviewed. How it works and how to add a case are described in
[`tests/golden/README.md`](../tests/golden/README.md).

Targeted test:

```sh
node --test tests/codegen/direct/<file>.mjs
node --test tests/codegen/cli/<file>.mjs
node --test tests/codegen/ffi/<file>.mjs
```

Families and conventions are described in
[`tests/codegen/README.md`](../tests/codegen/README.md). Shared helpers live in
`tests/codegen/fixtures/cli.mjs` (`temporaryRoot`, `runPhp`, `snapshotFiles`,
`snapshotText`).

CLI tests use `bin/phpurs.js` by default and can replace it through
`PHPURS_TEST_CLI`. PHP execution tests disable the CLI OPcache.

The TAST smoke test compiles a real language fixture and executes its PHP:

```sh
npm run test:tast-smoke
PHPURS_TAST_PURS=/path/to/purs npm run test:tast-smoke
PHPURS_TAST_FIXTURE=FunctionFFIBoundary npm run test:tast-smoke
```

`tests/tast/smoke.mjs` finds the built fork under `../../purescript` by
default. `PHPURS_TAST_PURS` accepts its executable or checkout directory.
The script puts that executable on a private `PATH`, and the language runner
checks that the generated CoreFn contains TAST declarations before invoking
phpurs. A missing default fork skips the smoke test; an invalid explicit
compiler path fails. This smoke test is separate from `npm run check`.

Language fixtures and PHP packages have their own runners:

```sh
./bin/test FunctionFFIBoundary     # targeted fixture, existing bundle
./bin/test --skip-before=TCO      # suite starting at TCO
./bin/test -c                    # rebuild and run with cleared caches
./bin/modtest                    # sibling package suites
```

`bin/test` validates selections before preparing the project and distinguishes
PureScript compilation, PHP generation and execution failures. It prints the
first failure's diagnostic and stops. Isolated tests of its control flow live in
`tests/codegen/cli/language-runner.mjs`; they simulate executables without
compiling fixtures. `tests/runner` is scratch space: do not keep personal
sources there.

`bin/modtest` counts executable suites in the sibling packages, reports their
absence and stops at the first failure. Its isolated tests live in
`tests/codegen/cli/sibling-runner.mjs`.

Library wrappers share `bin/test-package`, covered by
`tests/codegen/cli/package-runner.mjs`. The
[library guide](libraries.md) describes configuration selection/restoration,
FFI tests and the `format:packages` and `format:packages:check` commands.

## Benchmarks

The runner and performance fixtures live in `altbak.pub-phpurs`; they are not
part of `npm run test:codegen`.

```sh
cd ../../altbak.pub-phpurs
bin/php/run -c          # rebuild + 14 benchmarks
bin/php/run --run-only  # benchmarks on the existing output
```

Compare every measurement with the official baselines in altbak.pub's
`README.md`, using the same workloads and PHP options. For a refactor, also
check behaviour and PHP output for frozen inputs.

## Cleaning

`npm run clean` removes local outputs and caches (`output`, `.spago`,
`.purmeta`, `bin/phpurs.js`, the runner's output/cache directories,
`.tmp-home` and `.tmp-cache`).
`npm run clean -- --dry-run` lists the targets without deleting anything. No
target outside the repository is accepted.

## Generated outputs

- `output/`, `.spago/`, `.purmeta/`, caches and both compiler binaries are ignored.
- The npm package is filtered by `.npmignore`; do not reintroduce audits, tests
  or caches there.
- Historical audits stay in `audit/` and are indexed by `audit/README.md`.

## Refactor rules

- An extracted module keeps the public API and the PHP output.
- Build and run targeted tests after each extraction.
- Check identical PHP output for `--main App --no-cache` when touching the
  generator.
- Do not mix a code move with an algorithm change.
