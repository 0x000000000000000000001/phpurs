# Quality record (`v1.3.1`)

Verification evidence, benchmark baseline, and test coverage for `phpurs` `v1.3.1`.

See [Publication scope](publication-scope.md) for SemVer `1.x` compatibility
commitments, [Benchmark protocol](benchmark-protocol.md) for measurement rules,
and [Release procedure](release.md) for publication gates.

## Compiler, language, and ecosystem test gates

Every commit on `main` and every pull request runs the full blocking CI matrix
(`.github/workflows/check.yml`):

| Gate | Command | Scope |
| --- | --- | --- |
| Toolchain & manifest pin | `npm run check:toolchain` | Cross-checks `tools/check/toolchain.json`, `bootstrap-sources.json` (compiler + `gopurs 1.5.0` + `altbak.pub` + 33 `phpurs-*` libs), and `flake.lock` |
| Version sync | `node tools/docs/sync-docs.mjs --check` | Verifies `package.json`, `src/Main/Options.purs`, `flake.nix`, `install.sh`, `README.md`, `docs/quality.md`, `docs/publication-scope.md` match |
| Formatting | `npm run format:check` | `purs-tidy` across all PureScript sources + `prettier` across JS/MJS/JSON/YAML |
| Architecture & conventions | `npm run check:conventions` | Layer boundaries, module/function size limits, clean imports, host FFI parity, hygiene (290 modules, 0 errors, 0 warnings) |
| Source map | `npm run check:source-map` | All 290 compiler modules mapped in [docs/compiler/source-map.md](compiler/source-map.md) |
| Documentation | `npm run check:docs` | All Markdown links, heading anchors, and language consistency |
| Shell scripts | `npm run check:shell` | `bash -n` and `shellcheck -x` across `install.sh`, `bin/*`, `tools/*/*.sh` |
| Golden corpus | `npm run test:golden` | 13 byte-for-byte PHP snapshots across 12 cases (ADT, TCO, records, arrays, branches, nullable, FFI, runtime, entrypoints, bundle) |
| Codegen & FFI tests | `npm run test:codegen` | 335 tests across 83 suites (`tests/codegen/{tast,codegen,phppass,printer,cli,ffi}/`) executing generated PHP under PHP 8.4 and PHP 8.5 (typed AST passes, property tests, module cache, `--dev`/`--release`/`--watch`/`-q`, Composer DX and FFI namespace diagnostics, idiomatic & legacy FFI, dual-ABI callback adaptation, 100-request worker-mode CAF isolation) |
| JS == Native parity | `node tools/check/check-output-identity.mjs hosts` | Byte-for-byte identical PHP & JSON output between `bin/phpurs.js` and `bin/phpurs-native` across `hello-world`, `hello-ffi`, and `task-list-api` (Release, `--dev`, `--bundle`) |
| HTTP + SQLite e2e app | `node examples/task-list-api/test.mjs` | Full CRUD HTTP JSON API + SQLite WAL persistence + graceful `SIGTERM` shutdown across modular JIT, bundle-only JIT, and `--dev` |
| Passing fixtures corpus | `npm run test:passing` | **319 / 319** active PureScript compiler passing fixtures executed in Release modular + bundle + PHP 8.5 JIT and `--dev` (4 parallel CI shards, zero `purs`) |
| Sibling library suites | `npm run test:libraries` | **11 / 11** `phpurs-*` test suites (`console`, `enums`, `partial`, `record`, `refs`, `st`, `strings-extra`, `unfoldable`, `unsafe-coerce`, `nullable`, `simple-json`) in modular + bundle + JIT |
| Benchmark & compile guardrails | `npm run test:bench-guard` | 2-layer CI guardrail on pinned `altbak.pub` `AppWip` (with `AppAll` fallback: **148 / 148** exact oracles, `--profile-build` invariants, structural codegen sentinels, calibrated compile & runtime anti-explosion caps) |
| Nix reproducibility | `nix flake check` / `nix build` | Blocking flake check, package build, and devShell on Linux CI |
| Multi-OS release smoke | `npm run test:smoke` | Native binaries on `linux-amd64`, `linux-arm64`, `darwin-arm64` + `install.sh --from-file` + SHA-256 + GitHub build provenance attestations |

## Runtime benchmark baseline (`altbak.pub`, 151/151 Stable)

Measured on Apple M4 Pro (macOS arm64, PHP 8.5.4 Zend JIT, Node 24 / V8), 3-process validated medians across all 3 PHP columns (`phpurs`, `PHP FFI (FP)`, `PHP FFI (imp.)`), archived in `altbak.pub` (`2026-12-13-phpurs-full151.json`, [PHP table](https://github.com/0x000000000000000000001/altbak.pub#php)):

| Group | Coverage | `phpurs` | `PHP FFI (FP)` | `PHP FFI (imp.)` | `phpurs` vs `purs` JS | `phpurs` vs C (`-O3`) |
| --- | --- | ---: | ---: | ---: | --- | --- |
| **Full suite (all Stable)** | **151 / 151** | **234.32 ms** | **2184.01 ms** | **330.08 ms** | **0.69×** (`Q₂/JS = 0.71×`, `G/JS = 0.37×`) | **9.36×** (`μ/C = 69.47×`, `Q₄/C = 525.29×`, `G/C = 26.45×`) |

Every single one of the **151 / 151** benchmarks validates its exact oracle and is promoted to `Stable`.
Across the full 151-benchmark suite, `phpurs` is `1.45×` faster than `purs` JS (`234.32 ms` vs `340.71 ms`), `1.41×` faster than hand-written imperative PHP (`330.08 ms`), and `9.32×` faster than hand-written functional PHP (`2184.01 ms`).
All optimizations are general, semantics-preserving compiler passes or library
improvements (unboxed loops, `tailRec`/`tailRecM` lowering including PBO-inlined
step bodies, `EffectDirect` companion calls and leaf inlining, `TcoRecordOpt` and
`ArrayLoops.FoldScalar` record scalarization, array/list pipeline deforestation,
native `ArrayLoops.Sort` / `ArrayLoops.Nub` Schwartzian `\array_multisort`,
`ArrayLoops.FoldSnoc` COW `snoc` lowering,
`Simplify.PartialHof` top-level HOF specialization, `Simplify.OrdDeforest`
lexicographical and trichotomy folding, post-clean `TailInline` + `BranchClean.Refine`
+ `BranchClean.CopyCompact`, `PropPromote.LicmAdt` guarded ADT field hoisting,
dictionary method lifting, chained CAF hoisting, zero-cost ADT tags, fast ASCII
string paths and `\G`-anchored `RegexCursor`, monomorphic unboxed FFI calls,
and zero-overhead dual-ABI FFI closure preservation)
covered by generalized regression tests.

## End-to-end compilation baseline (`b8x`, 2,711 modules)

Measured end-to-end on the real production application `b8x` (2,711 modules,
`Test.Main`, Apple M4 Pro, median of 5 measured rounds after 1 warmup, archived in
`2026-12-13-phpurs-b8x-compilation-opt.json`, [Focus on `b8x`](https://github.com/0x000000000000000000001/altbak.pub#focus-on-b8x-js-vs-go-vs-php-end-to-end-compilation-2711-modules-testmain)):

| Scenario | `purs → JS` | `iris → JS` | `phpurs` (Release) | `phpurs` (`--dev`) |
| --- | ---: | ---: | ---: | ---: |
| Cold (fresh `output/`) | `25.92 s` | `2.72 s` | `9.62 s` (`0.37×`) | **`4.59 s`** (`0.18×`) |
| Inc 1-file (entry literal) | `1.13 s` | `2.39 s` | `0.30 s` (`0.26×`) | **`0.27 s`** (`0.24×`) |
| Inc 1-file (entry export) | `1.14 s` | `2.33 s` | `0.29 s` (`0.26×`) | **`0.26 s`** (`0.23×`) |
| Inc 1-file (shared utility) | `20.02 s` | `2.35 s` | `2.00 s` (`0.10×`) | **`0.30 s`** (`0.02×`) |
| **Total** | **`48.21 s`** | **`9.80 s`** | **`12.22 s` (`0.25×`)** | **`5.42 s` (`0.11×`)** |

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
