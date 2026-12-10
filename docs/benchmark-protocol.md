# Benchmark protocol

This page defines what the published `phpurs` performance numbers mean, how
official reference campaigns are measured, and how CI guardrails protect against
regressions without flaking on shared runners.

Official baselines live in
[`altbak.pub`](https://github.com/0x000000000000000000001/altbak.pub#php).
Every optimization motivated by `altbak.pub` must be a **general,
semantics-preserving pass** backed by generalized regression tests, never a
narrow pattern match tailored to a single benchmark.

## Two distinct measurements

- **Application runtime (`altbak.pub` PHP suite, 146 benchmarks):** execution
  time of generated PHP 8.5 code under Zend OPcache JIT (`opcache.jit=1255`,
  `opcache.jit_buffer_size=128M`), measured by the benchmark harness's own
  calibrated batch loop (`best of 10` per process, median across 3 independent
  processes).
- **End-to-end cold compilation (`altbak.pub` `#### ... to PHP`, 21 projects):**
  wall-clock and internal `[phpurs] backend total` time (including the embedded
  `mu` frontend, PBO optimization, PHP codegen, and file emission) from a clean
  `output/` directory with `--no-cache`.

Do not conflate compilation speed with application runtime speed.

## Reference measurement conditions (Apple M4 Pro)

Published tables in `altbak.pub` and [`README.md`](../README.md) are measured on
an idle **Apple M4 Pro** (10 performance cores + 4 efficiency cores, macOS
arm64) running PHP 8.5.4 NTS with Zend OPcache JIT (`1255`) and Node.js 24 (V8).

### Runtime campaign protocol

1. Freeze the isolated benchmark build (`bin/php/driver.py --wip-included --build-only --clean`)
   and verify generated contracts (`test/native/php/generated.py`).
2. Run **3 independent sequential processes** on an idle machine via
   `bin/benchmark/measure.py` (14 core + 129 library/macro benchmarks = 143
   in-process benchmarks) and `bin/php/diagnostics.py --mode pure` (3 standalone
   diagnostics: `ArrayIndexing`, `JsonDecoding`, `JsonTypedAst`).
3. Validate **100% of exact oracles** on every process run; reject any run with
   non-finite timings, uncalibrated batch sizes, or oracle mismatch.
4. Compute the **per-benchmark median** across the 3 processes. Totals are the
   exact sum of per-benchmark medians; ratios (`/C`, `/JS`) and summary
   statistics (`μ`, `Q₂`, `Q₄`, `G`) are computed over matched benchmark sets.
5. Archive raw per-process samples and toolchain metadata in
   `altbak.pub/docs/benchmark-results/*.json` (for `v1.1.0`:
   [`2026-12-10-phpurs-wave25-full146.json`](https://github.com/0x000000000000000000001/altbak.pub/blob/main/docs/benchmark-results/2026-12-10-phpurs-wave25-full146.json)).

### Compilation campaign protocol

1. Run `bin/php/compile_bench.py --rounds 3` across 21 representative projects
   (`altbak.pub` `App`, `AppAll`, and 19 `phpurs-*` libraries).
2. Remove `output/`, `.phpurs-cache`, and `.mu-cache` before every run and pass
   `--no-cache`.
3. Run 1 warmup per host (`js`, `native`, `native-dev`), verify **byte-for-byte
   identical output** between the JS host and Native Go host on every project,
   then run 3 interleaved rounds in rotating host order (`[js, native, dev]`,
   `[native, dev, js]`, `[dev, js, native]`).
4. Report per-project medians (both wall-clock and `[phpurs] backend total`) and
   archive raw samples in
   [`2026-12-09-phpurs-compile-opt.json`](https://github.com/0x000000000000000000001/altbak.pub/blob/main/docs/benchmark-results/2026-12-09-phpurs-compile-opt.json).

## CI benchmark & compile-time guardrails

Shared GitHub Actions runners exhibit too much background CPU variance for tight
microbenchmark assertions (`±5%` would flake constantly). Instead, CI runs a
two-layer guardrail (`tools/test/ci-benchmark-guard.mjs`) against the pinned
`altbak.pub` revision recorded in [`bootstrap-sources.json`](../bootstrap-sources.json):

- **Layer 1 (Deterministic invariants, 0% timing noise, blocking):**
  - Clean zero-`purs` compilation of `AppWip` (with `AppAll` legacy fallback;
    143 benchmarks) in Release (`--profile-build`) and `--dev`.
  - `--profile-build` status `completed`, zero failed/cancelled spans, zero
    rewrite-limit warnings, `>= 200` emitted modules.
  - Structural codegen sentinels on hot emitted files (`tco_loop_` in
    `Test.TCO`, static arity `2` on `phpurs_adapt_fn` in `Data.Ord`, fused loops
    in `Test.StateMonad` and `Test.LazyEvaluation`, `tco_eff_loop_` with zero
    `Control_Monad_Rec_Class_Loop` allocations in `Test.STRefWrite10000`, and
    `php -l` syntax checks).
  - Exact oracle validation for all **143 / 143** benchmarks via
    `altbak.pub/bin/benchmark/validate.py`.
- **Layer 2 (Runner-calibrated anti-explosion caps, blocking):**
  - Calibrates the runner with a deterministic pure PHP JIT loop (`M4 Pro`
    reference `26.1 ms`, clamped `scale ∈ [1.0, 4.0]`).
  - **Compile ceilings:** Release `<= 90 s`, `--dev <= 60 s`, single-module
    compile `<= 15 s`, and `--dev <= 1.35×` Release.
  - **Runtime ceilings:** 103 Stable total and 143 total `<= 3.5×` calibrated
    M4 Pro baseline; per-benchmark cap `<= 5.0×` calibrated baseline (with a
    minimum baseline `>= 200 μs` and absolute delta `> 3,000 μs`) to catch
    targeted regressions (e.g. accidental closure wrapping or broken fast paths)
    without false positives.
  - Publishes a Markdown summary table (compile phases, slowest modules, runtime
    totals, highest ratios) to `$GITHUB_STEP_SUMMARY`.

## Reproducing locally

```bash
# Run the exact CI guardrail locally against a sibling altbak.pub checkout
node tools/test/ci-benchmark-guard.mjs \
  --bin bin/phpurs-native \
  --altbak ../../altbak.pub \
  --lib-root ..
```
