# Repository tooling

Maintenance, build, verification, documentation, and test scripts for `phpurs`,
grouped by role. Most entry points are exposed as `npm run` scripts in
[`package.json`](../package.json).

## [`build/`](build/): Compiler builds and cleanup

| Script | Command | Purpose |
| --- | --- | --- |
| [`build-js.mjs`](build/build-js.mjs) | `npm run build` | Run `spago build` into `output/`, automatically using sibling `-phpurs` worktrees when present. |
| [`bundle.mjs`](build/bundle.mjs) | `npm run build` | Bundle `output/Main/index.js` into the self-fingerprinted `bin/phpurs.js` executable via esbuild. |
| [`build-native.sh`](build/build-native.sh) | `npm run build:native` | Build the standalone Rust native host (`bin/phpurs-native`) from `mu`, `pbo`, and `phpurs` via `purust` and Cargo. |
| [`build-native-go.sh`](build/build-native-go.sh) | `npm run build:native:go` | Build the alternative standalone Go native host (`bin/phpurs-native`) from `mu`, `pbo`, and `phpurs` via `gopurs`. |
| [`fetch-native-deps.mjs`](build/fetch-native-deps.mjs) | CI / manual | Fetch pinned `purust-*` or `gopurs-*` native-host support libraries from a `bootstrap-sources.json` manifest. |
| [`clean.mjs`](build/clean.mjs) | `npm run clean` | Remove generated build outputs, binaries, and local caches (`--dry-run` previews targets). |

## [`check/`](check/): Static checks and parity gates

| File | Command | Purpose |
| --- | --- | --- |
| [`check-conventions.mjs`](check/check-conventions.mjs) | `npm run check:conventions` | Enforce module headers, size limits, layer boundaries, budget literals, `PhpRaw` rules, `.js`/`.go` host FFI parity, em-dash prohibition, and test naming (`conventions:update` refreshes [`conventions-baseline.json`](check/conventions-baseline.json)). |
| [`conventions-rules.mjs`](check/conventions-rules.mjs) | Imported | Layer boundary rules, forbidden imports, and PureScript declaration/import parsers used by `check-conventions.mjs`. |
| [`check-docs.mjs`](check/check-docs.mjs) | `npm run check:docs` | Verify Markdown links, heading anchors, English consistency, orphan docs, and structural doc targets (`--strict` promotes warnings to errors). |
| [`check-shell.sh`](check/check-shell.sh) | `npm run check:shell` | Run `bash -n` and `shellcheck -x` across `install.sh`, `bin/*`, and `tools/*/*.sh`. |
| [`check-toolchain.mjs`](check/check-toolchain.mjs) | `npm run check:toolchain` | Cross-check [`toolchain.json`](check/toolchain.json), `spago.yaml`, `bootstrap-sources.json`, `flake.nix`, `flake.lock`, and CI pins. |
| [`check-output-identity.mjs`](check/check-output-identity.mjs) | `npm run check:identity` | Compare emitted PHP trees, SHA-256 manifests, or byte-for-byte JS vs native host outputs (`snapshot`, `compare`, `diff`, `hosts`). |
| [`check-commit-msg.mjs`](check/check-commit-msg.mjs) | `npm run check:commit` | Validate Conventional Commits format for PR titles and commit messages. |
| [`check-tast.mjs`](check/check-tast.mjs) | Used by `bin/test*` | Verify a `corefn.json` file contains TAST `dataDecls` and `classDecls` before invoking the backend. |
| [`private-corpus-gate.mjs`](check/private-corpus-gate.mjs) | CI / release | Dispatch, await, or verify the confidential private-corpus commit status gate. |
| [`conventions-baseline.json`](check/conventions-baseline.json) | Data | Authoritative maintainability debt baseline read by `check-conventions.mjs`. |
| [`toolchain.json`](check/toolchain.json) | Data | Pinned local paths and Git revisions for `purescript-backend-optimizer` and `mu`. |

## [`docs/`](docs/): Generated documentation and release sync

| Script | Command | Purpose |
| --- | --- | --- |
| [`docs-source-map.mjs`](docs/docs-source-map.mjs) | `npm run docs:source-map` / `check:source-map` | Generate or verify [`docs/compiler/source-map.md`](../docs/compiler/source-map.md) from module `-- \|` headers. |
| [`sync-docs.mjs`](docs/sync-docs.mjs) | `npm run sync:docs` / `check:docs` | Synchronize or verify the `package.json` version across compiler options, Nix flake, installer, README, and governance docs. |
| [`gen-readme-charts.mjs`](docs/gen-readme-charts.mjs) | `node tools/docs/gen-readme-charts.mjs` | Regenerate (or `--check`) the dark and light SVG benchmark charts under `docs/assets/`. |

## [`test/`](test/): Qualification, smoke, and benchmark runners

| File | Command | Purpose |
| --- | --- | --- |
| [`run-passing.mjs`](test/run-passing.mjs) | `npm run test:passing` | Autonomous zero-`purs` runner for `tests/passing/*.purs` with `.mu-cache` warming, parallel workers, JIT, `--dev`, and CI sharding. |
| [`passing-fixtures.mjs`](test/passing-fixtures.mjs) | Imported | Fixture exclusion maps, shard selection, runner workspace setup, and process helpers for `run-passing.mjs`. |
| [`run-library-tests.mjs`](test/run-library-tests.mjs) | `npm run test:libraries` | Compile and execute sibling `phpurs-*` library test suites in modular and bundle modes. |
| [`ci-benchmark-guard.mjs`](test/ci-benchmark-guard.mjs) | `npm run test:bench-guard` | Two-layer `polypurs` `AppWip` (with `AppAll` fallback) CI guardrail (143/143 oracles, `--profile-build` invariants, codegen sentinels, and calibrated compile/runtime caps). |
| [`bench-guard-config.mjs`](test/bench-guard-config.mjs) | Imported | Thresholds, CLI parsing, baseline loading, sentinel checks, and Markdown summary formatting for `ci-benchmark-guard.mjs`. |
| [`release-smoke.mjs`](test/release-smoke.mjs) | `npm run test:smoke` | End-to-end smoke check covering `--version`, `--help`, `install.sh --from-file`, `phpurs init`, idiomatic FFI, and examples. |
| [`self-compile-corpus.mjs`](test/self-compile-corpus.mjs) | CI / manual | Compile the full compiler workspace (`mu + PBO + phpurs`) in Release and `--dev` modes and verify every emitted PHP file with `php -l`. |
| [`fetch-phpurs-libs.mjs`](test/fetch-phpurs-libs.mjs) | CI / manual | Parallel shallow-fetch of pinned sibling `phpurs-*` repositories declared in [`bootstrap-sources.json`](../bootstrap-sources.json). |
| [`spago-helper.mjs`](test/spago-helper.mjs) | Imported | Shared `spago fetch` and `.purs-version-shim` helper used by the passing, library, and benchmark runners. |
| [`format-packages.mjs`](test/format-packages.mjs) | `npm run format:packages` / `format:packages:check` | Format or check maintained PHP FFI and test files across sibling `phpurs-*` checkouts. |
