# Quality record (`v0.1.1`)

Verification evidence, benchmark baseline, and test coverage for `phpurs` `v0.1.1`.

## Compiler and codegen test suite

Every change is verified by `npm run check`:

| Gate | Command | Scope |
| --- | --- | --- |
| Formatting | `npm run format:check` | `purs-tidy` across all PureScript sources + `prettier` across JS/MJS/JSON/YAML |
| Architecture & conventions | `npm run check:conventions` | Layer boundaries, module/function size limits, clean imports |
| Source map | `npm run check:source-map` | 100+ compiler modules mapped in [docs/compiler/source-map.md](compiler/source-map.md) |
| Documentation | `npm run check:docs` | All Markdown links, heading anchors, and language consistency |
| Shell scripts | `npm run check:shell` | `bash -n` and `shellcheck -x` across `install.sh`, `bin/*`, `tools/*.sh` |
| Golden corpus | `npm run test:golden` | 13 byte-for-byte PHP snapshots across 12 cases (ADT, TCO, records, arrays, branches, nullable, FFI, runtime, entrypoints, bundle) |
| Codegen & FFI tests | `npm run test:codegen` | 192+ tests executing generated PHP under real PHP 8.4/8.5 (typed AST passes, property tests, module cache, CLI options/`init`, idiomatic & legacy FFI, bundle + modular parity) |
| Release smoke | `npm run test:smoke` | Native binary `--version`, `--help`, `install.sh --from-file`, `phpurs init`, modular + bundle execution, idiomatic PHP FFI |

## Benchmark baseline (`altbak.pub`, 106 Stable)

Measured on Apple M4 Pro (macOS arm64, PHP 8.5.4 Zend JIT, Node 24 / V8), 3-process clean idle medians, archived in `altbak.pub` ([`2026-12-08-phpurs-wave12-full106.json`](https://github.com/0x000000000000000000001/altbak.pub/blob/main/docs/benchmark-results/2026-12-08-phpurs-wave12-full106.json)):

| Metric | Value | Notes |
| --- | --- | --- |
| Status | **106 / 106 measured Stable** (`n=106/146` in `altbak.pub`) | Every measured core & library benchmark passes output & hash verification; 40 newly added macro benchmarks are currently WIP |
| Total runtime (106 tests) | **192.99 ms** | Core+Lib 103 tests: `90.49 ms`; Diagnostics 3 suites: `102.50 ms` |
| Total ratio vs `purs` JS | **0.77×** (`1.30×` faster than V8) | Geometric mean `G/JS = 0.91×`, median `Q₂/JS = 1.38×`, mean `μ/JS = 1.82×`, worst `Q₄/JS = 7.41×` |
| Total ratio vs hand-written imperative PHP | **0.59×** (`1.68×` faster) | Hand-written imperative PHP FFI total: `324.45 ms` |
| Total ratio vs C (`-O3`) | **8.27×** | Median `Q₂/C = 40.60×`, geometric mean `G/C = 66.86×` |

All optimizations are general, semantics-preserving compiler passes or library improvements (unboxed loops, `tailRec`/`tailRecM` lowering, array/list pipeline deforestation, record scalarization, zero-cost ADT tags, fast ASCII string paths, monomorphic unboxed FFI calls) covered by generalized regression tests.

## Real-world validation

- **56 sibling `phpurs-*` library ports** (`prelude`, `effect`, `console`, `aff`, `arrays`, `strings`, `foldable-traversable`, `refs`, `exceptions`, `datetime`, `simple-json`, `yoga-json`, …) built and exercised with PHPUnit / PureScript test suites.
- **Real production application (`b8x`, 2,711 modules):** 27 idiomatic PHP 8 FFI modules (`amphp/postgres`, `amphp/http-client`, `thesis/amqp`, `aws/aws-sdk-php`, `paragonie/paseto`, `symfony/uid`, `symfony/mailer`, Revolt timers/signals, HTML/JSON/config) compiled with `phpurs-native` in both modular and `--bundle` modes and validated by 7 standalone PHP FFI suites and integration tests.
