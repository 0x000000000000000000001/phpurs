# Quality record (`v1.0.0`)

Verification evidence, benchmark baseline, and test coverage for `phpurs` `v1.0.0`.

See [Publication scope](publication-scope.md) for SemVer `1.x` compatibility
commitments, [Benchmark protocol](benchmark-protocol.md) for measurement rules,
and [Release procedure](release.md) for publication gates.

## Compiler, language, and ecosystem test gates

Every commit on `main` and every pull request runs the full blocking CI matrix
(`.github/workflows/check.yml`):

| Gate | Command | Scope |
| --- | --- | --- |
| Toolchain & manifest pin | `npm run check:toolchain` | Cross-checks `tools/check/toolchain.json`, `bootstrap-sources.json` (compiler + `gopurs 1.3.0` + `altbak.pub` + 33 `phpurs-*` libs), and `flake.lock` |
| Version sync | `node tools/docs/sync-docs.mjs --check` | Verifies `package.json`, `src/Main/Options.purs`, `flake.nix`, `install.sh`, `README.md`, `docs/quality.md`, `docs/publication-scope.md` match |
| Formatting | `npm run format:check` | `purs-tidy` across all PureScript sources + `prettier` across JS/MJS/JSON/YAML |
| Architecture & conventions | `npm run check:conventions` | Layer boundaries, module/function size limits, clean imports (105 modules, 0 errors, 0 warnings) |
| Source map | `npm run check:source-map` | All 105 compiler modules mapped in [docs/compiler/source-map.md](compiler/source-map.md) |
| Documentation | `npm run check:docs` | All Markdown links, heading anchors, and language consistency |
| Shell scripts | `npm run check:shell` | `bash -n` and `shellcheck -x` across `install.sh`, `bin/*`, `tools/*/*.sh` |
| Golden corpus | `npm run test:golden` | 13 byte-for-byte PHP snapshots across 12 cases (ADT, TCO, records, arrays, branches, nullable, FFI, runtime, entrypoints, bundle) |
| Codegen & FFI tests | `npm run test:codegen` | 195 tests executing generated PHP under PHP 8.4 and PHP 8.5 (typed AST passes, property tests, module cache, `--dev`/`--release`/`--watch`/`-q`, idiomatic & legacy FFI, dual-ABI callback adaptation, 100-request worker-mode CAF isolation) |
| JS == Native parity | `node tools/check/check-output-identity.mjs hosts` | Byte-for-byte identical PHP & JSON output between `bin/phpurs.js` and `bin/phpurs-native` across `hello-world`, `hello-ffi`, and `task-list-api` (Release, `--dev`, `--bundle`) |
| HTTP + SQLite e2e app | `node examples/task-list-api/test.mjs` | Full CRUD HTTP JSON API + SQLite WAL persistence + graceful `SIGTERM` shutdown across modular JIT, bundle-only JIT, and `--dev` |
| Passing fixtures corpus | `npm run test:passing` | **319 / 319** active PureScript compiler passing fixtures executed in Release modular + bundle + PHP 8.5 JIT and `--dev` (4 parallel CI shards, zero `purs`) |
| Sibling library suites | `npm run test:libraries` | **11 / 11** `phpurs-*` test suites (`console`, `enums`, `partial`, `record`, `refs`, `st`, `strings-extra`, `unfoldable`, `unsafe-coerce`, `nullable`, `simple-json`) in modular + bundle + JIT |
| Benchmark & compile guardrails | `npm run test:bench-guard` | 2-layer CI guardrail on pinned `altbak.pub` `AppAll` (**143 / 143** exact oracles, `--profile-build` invariants, structural codegen sentinels, calibrated compile & runtime anti-explosion caps) |
| Nix reproducibility | `nix flake check` / `nix build` | Blocking flake check, package build, and devShell on Linux CI |
| Multi-OS release smoke | `npm run test:smoke` | Native binaries on `linux-amd64`, `linux-arm64`, `darwin-arm64` + `install.sh --from-file` + SHA-256 + GitHub build provenance attestations |

## Runtime benchmark baseline (`altbak.pub`, 146/146 validated)

Measured on Apple M4 Pro (macOS arm64, PHP 8.5.4 Zend JIT, Node 24 / V8), 3-process clean idle medians, archived in `altbak.pub` ([`2026-12-09-phpurs-v1-full146.json`](https://github.com/0x000000000000000000001/altbak.pub/blob/main/docs/benchmark-results/2026-12-09-phpurs-v1-full146.json)):

| Suite | Coverage | Total runtime | Ratio vs `purs` JS | Ratio vs hand-written PHP | Ratio vs C (`-O3`) |
| --- | --- | --- | --- | --- | --- |
| **Stable** (core + library + diagnostics) | **106 / 106** | **191.18 ms** | **0.76×** (`G/JS = 0.93×`, `1.31×` faster than V8) | **0.59×** (`1.70×` faster than `324.45 ms`) | **8.19×** (`G/C = 68.13×`) |
| **WIP** (40 newly added macro benchmarks) | **40 / 40** | **226.67 ms** | **3.23×** (`G/JS = 3.67×`) | - | **167.10×** (`G/C = 244.30×`) |
| **Full suite** | **146 / 146** | **417.85 ms** | **1.30×** (`G/JS = 1.35×`) | - | **16.93×** (`G/C = 96.67×`) |

Every single one of the **146 / 146** benchmarks validates its exact oracle.
All optimizations are general, semantics-preserving compiler passes or library
improvements (unboxed loops, `tailRec`/`tailRecM` lowering, array/list pipeline
deforestation, record scalarization, zero-cost ADT tags, fast ASCII string
paths, monomorphic unboxed FFI calls, zero-overhead dual-ABI FFI closure
preservation) covered by generalized regression tests.

## Cold compilation baseline (`altbak.pub`, 21 projects)

Measured end-to-end (`mu` frontend + PBO + PHP codegen + emit, `--no-cache`,
fresh `output/` per run, median of 3 interleaved rounds after 1 warmup, **2,283
emitted files verified byte-exact** between JS host and Native Go host),
archived in [`2026-12-09-phpurs-compile-opt.json`](https://github.com/0x000000000000000000001/altbak.pub/blob/main/docs/benchmark-results/2026-12-09-phpurs-compile-opt.json):

| Host / Profile | 19 `phpurs-*` libs total | All 21 projects total (`+ App + AppAll`) | Median `Q₂/JS` | Geometric mean `G/JS` |
| --- | --- | --- | --- | --- |
| `phpurs` JS host (Node.js V8) | `43.96 s` | `51.23 s` | `1.00×` | `1.00×` |
| `phpurs` Native Go host (Release) | `8.30 s` (`0.19×`) | `9.74 s` (`0.19×`) | **`0.19×`** | **`0.19×`** |
| `phpurs` Native Go host (`--dev`) | **`5.35 s`** (`0.12×`) | **`6.35 s`** (`0.12×`) | **`0.15×`** | **`0.14×`** |

## Real-world validation

- **33 pinned public `phpurs-*` libraries** (`bootstrap-sources.json`) plus 56
  ecosystem ports built and exercised across PureScript and PHP test suites.
- **Complete runnable HTTP + SQLite service (`examples/task-list-api`):** pure
  PureScript domain & routing + idiomatic PHP 8 PDO SQLite WAL + raw TCP HTTP
  server + graceful `SIGINT`/`SIGTERM` shutdown.
- **Real production application (`b8x`, 2,711 modules):** 27 idiomatic PHP 8 FFI
  modules (`amphp/postgres`, `amphp/http-client`, `thesis/amqp`,
  `aws/aws-sdk-php`, `paragonie/paseto`, `symfony/uid`, `symfony/mailer`, Revolt
  timers/signals, HTML/JSON/config) compiled with `phpurs-native` in both
  modular and `--bundle` modes and validated by 7 standalone PHP FFI suites and
  integration tests.
