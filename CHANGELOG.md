# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [1.5.0] - 2026-12-30

### Added

- **Whole-program `Purlog.Demand` pruning, Post-PBO demand & `StubCache` v2:**
  - Pinned `purlog` (`v0.1.0`, `ab8023c`) and added whole-program release declaration reachability and export demand analysis (`Phpurs.Analysis.PurlogDemand`, `Phpurs.Analysis.PurlogDemand.Facts`) backed by `StubCache` v2.
  - Added whole-program Post-PBO demand pruning and cache wake-up (`Main.Generate.PostPbo`, `Main.GenerateNative.PostPbo`, `Phpurs.Build.PostPbo`, `CacheBin` v5 / `meta-index-v5.bin`) consuming PBO's shared `PostPboDemand` analysis across both JS and native hosts.
- **Opt-in persistent build daemon & idiomatic FFI enhancements:**
  - Added the opt-in persistent build daemon (`--daemon`, `--no-daemon`, `--socket`, and `phpurs daemon <start|stop|status>`) with warm in-memory `mu` state (`Main.Daemon`, `Main.Daemon.Snapshot`, `Phpurs.Build.WarmState`, `Phpurs.Build.DaemonHost`) across JS, Rust, and Go hosts.
  - Expanded idiomatic PHP 8 FFI support and conversion coverage (`tests/codegen/ffi/idiomatic-ffi.mjs`).

### Changed

- **O(N) runtime reachability scanning & import pruning:**
  - Replaced quadratic `computeRuntimeReachable` scanning with a single-pass O(N) byte scanner (`Phpurs.Printer.ModuleScan` across JS, Rust, and Go hosts) and pruned unused `require_once` imports and unreachable runtime modules during emission.
- **PHP-AST, loop, and codegen optimizations:**
  - Added `RefScalarize`, `DeadSlots` CFG structuring, multi-return cross-module `EffectDirect`, and raw array push hoisting in `Phpurs.PhpPass`.
  - Added loop fusion for `List.fromFoldable`, `map id` / char-code pipelines, `Let`-wrapped `tailRec`, and local lambda lifting, plus direct lowering for Partial `STArray`, `Int` `rem`/`quot`, `replicate`, `slice`, and Int32 bit algebra.
- **Embedded `mu` and `purescript-backend-optimizer` refresh:**
  - Updated pinned `purescript-backend-optimizer` (`a9956e7` -> `748413e`: shared `PostPboDemand` pruning, `Purlog.Iteration` 0-CFA specialization, async `purmeta` cleanup, algebraic/branch fusion, and semantic fixes), `mu` (`478463a` -> `d038385`: `WarmMuCache` `globalEnv`/`globalKeyHashes` population, `Prim.Row.Union`/`Nub` and higher-rank/skolem/transitive-export checks, `-0.0` sign preservation, and UTF-16 surrogate escaping), and native host `purust` (`1.0.0` `52a5b9f` -> `1.5.0` `806d8cb`) across `tools/check/toolchain.json`, `bootstrap-sources.json`, `.github/workflows/check.yml`, `flake.nix`, and `flake.lock`.

### Fixed

- **Numeric, ordering, string, and liveness correctness hardening:**
  - Enforced 32-bit Int wraparound, Euclidean `div`/`mod`, IEEE-754 `fdiv` and `-0.0` literals, and IEEE-754 NaN `GT` fallback in `OrdDeforest` and `Simplify`.
  - Lowered `String` ordering to `strcmp` with `OrdStr` specialization, tracked outer-scope liveness in `StArrayHoist.Fold`, hardened `ScalarInduction` bounds, fixed Unicode whitespace `trim` (PCRE2) and `showChar` surrogates, and propagated `EntryPoint` `setExitCode`.

## [1.4.1] - 2026-12-23

### Added

- **Public large-corpus self-compilation stress test and sanitized CI release gate:**
  - Added `tools/test/self-compile-corpus.mjs` to compile the full `mu + PBO + phpurs` compiler workspace in both Release and `--dev` modes (~602 emitted PHP files) and syntax-check every file with `php -l`; wired into `.github/workflows/check.yml` (`native-build`) and `.github/workflows/release.yml` (`build-native` on `linux-amd64`).
  - Added `tools/check/private-corpus-gate.mjs` and its unit suite (`tests/codegen/cli/private-corpus-gate.mjs`) to dispatch, await, and verify the sanitized `private-corpus/phpurs` commit status in `.github/workflows/check.yml`, `.github/workflows/release.yml` (gating `publish-draft`), and `.github/workflows/publish.yml`.
- **Expanded pinned `phpurs-*` library catalog (`51` ports):**
  - Pinned 18 additional public `phpurs-*` ports (`catenable-lists`, `free`, `js-bigints`, `js-promise`, `js-promise-aff`, `js-uri`, `node-buffer`, `node-event-emitter`, `node-fs`, `node-http`, `node-net`, `node-path`, `node-process`, `node-streams`, `run`, `spec`, `uuid`, `yoga-json`) in `bootstrap-sources.json` and synchronized `docs/libraries.md` and `docs/migration.md`.

### Changed

- **Embedded `mu` and `purescript-backend-optimizer` refresh:**
  - Updated pinned `mu` (`d75eeee` -> `478463a`: freshening quantified type variables on local explicit signatures, alpha-renaming local binders shadowing top-level declarations, IEEE-754 negative-zero preservation in `parseNumber`/`ToJson`/CSE, avoiding double dictionary wrapping on local constrained bindings, preserving `Prim` magic constraints / local monomorphism / Rank-N `monoScheme`, and canonical `reExports` sorting).
  - Updated pinned `purescript-backend-optimizer` (`b3244b2` -> `a9956e7`: pre-finalizing proven restored headers for parallel scheduling and `Semantics` fixes) along with `tools/check/toolchain.json`, `flake.nix`, and `flake.lock`.
- **Autonomous Nix flake cleanup (removed obsolete `purs-tast` fork):**
  - Removed the legacy Haskell `purs-tast` input, `nix/purs-tast.nix`, `nix/purs-tast-package.nix`, `nix/patches/foundation-divisible-domain.patch`, and `tests/tast/smoke.mjs`. Both `nix build` and `nix develop` now use prebuilt upstream `purs 0.15.16` strictly for building the JS host and LSP, while `phpurs` compiles PureScript autonomously via embedded `mu`.

## [1.4.0] - 2026-12-17

### Added

- **Native Rust compiler host (`purust` + Cargo) as the default `phpurs-native` binary:**
  - Added full Rust host FFI bindings (`Cargo.toml`, `src/Main.rs`, `src/Phpurs/Build/*.rs`, `src/Phpurs/Frontend/MuHost/*.rs`, `src/Phpurs/Foreign/PhpScan.rs`, `src/Phpurs/Printer/Expr.rs`, `src/Phpurs/CodeGen/Pipeline.rs`, `src/Phpurs/Hash.rs`, `src/Phpurs/PhpAst/{FreeVars,Names}.rs`) and switched `tools/build/build-native.sh` (`npm run build:native`) to build `phpurs-native` via `purust` and Cargo with thin LTO, while preserving the Go host build as `npm run build:native:go` (`tools/build/build-native-go.sh`).
  - Updated `.github/workflows/check.yml` (`native-build`) and `.github/workflows/release.yml` (`build-native` across `linux-amd64`, `linux-arm64`, `darwin-arm64`) to build, verify JS/Native byte-for-byte identity, smoke-test, and attest the Rust `phpurs-native` release binaries using pinned `purust` (`52a5b9f`) and `tools/build/fetch-native-deps.mjs --prefix purust-`.
  - End-to-end `b8x` compilation (2,711 modules, cold + 3 incremental scenarios) drops to **`7.91 s`** in Release (`0.16×` vs `purs → JS`, faster than `iris` `9.79 s`) and **`4.11 s`** in `--dev` (`0.09×` vs `purs → JS`, `0.63 s` across 3 incremental rebuilds); 20-project cold compilation drops to **`5.89 s`** Release (`0.12×` vs JS host) and **`4.88 s`** `--dev` (`0.10×`).
- **Documentation & visual updates:**
  - Overhauled `docs/libraries.md` (with synchronized pinned `phpurs-*` port table and copy-pasteable `workspace.extraPackages` snippet via `tools/docs/sync-docs.mjs`), `docs/quickstart.md`, `docs/migration.md`, and `README.md` (pipeline diagram `docs/assets/phpurs-funnel.png` and incremental `b8x` benchmark charts `docs/assets/bench-b8x-inc-*.svg`).

### Changed

- **One-shot CLI fast path & native host optimizations:**
  - Added cached executable SHA-256 identity lookup (`exe_sha256_cached` / `exeSha256Cached`), one-shot batch-mode DAG execution (`MuDag.enableBatchMode` + `exitSuccess`), critical-path weight scheduling (`muDagComputeCPWeights`), and tuned worker concurrency in both Rust and Go native hosts.
- **Embedded toolchain and ecosystem pin refresh:**
  - Updated pinned `purescript-backend-optimizer` (`b3244b2`: closure-sharing and `SemLet` floating fixes plus Rust FFI alignment), `mu` (`d75eeee`), `purust` (`52a5b9f`), `gopurs` (`1.6.0`), `polypurs` (`654ef88`), and `flake.lock`.

## [1.3.1] - 2026-12-15

### Added

- **Automated npm + GitHub Release publication via OIDC Trusted Publishing:**
  - Added `.github/workflows/publish.yml` to verify GitHub build provenance attestations (`gh attestation verify`) and `SHA256SUMS`, publish `phpurs-X.Y.Z.tgz` to npm with `--provenance --access public` using GitHub Actions OIDC (Node 24 / npm 11+, zero `NPM_TOKEN` secret, zero local browser 2FA prompt), compare the published registry tarball byte for byte against the candidate archive, smoke-test `bin/phpurs.js --version`, and promote the draft GitHub Release.
  - Updated `.github/workflows/release.yml` to pack and attest `phpurs-X.Y.Z.tgz` + `phpurs-X.Y.Z-npm-SHA256SUMS` alongside the three native platform binaries on `linux-amd64`.

### Changed

- **Embedded toolchain and ecosystem pin refresh:**
  - Updated pinned `purescript-backend-optimizer` (`aee8b14`: lexical shadowing preservation in `Monomorphize`, pending rewrite dependency preservation, curried `Func` unification, Dev-profile `ExternDict` heuristics, capture propagation, and `TypeLam`/HOF inlining) and `mu` (`943245d`: `Prim.Int.{ToString,Add,Mul,Compare}` constraints, generalized `Reflectable`/`Row.Union`/WTF-8 handling, and right-hand duplicate-label order in `Prim.Row.Union`).
  - Updated pinned `gopurs` native host to `1.5.0`, refreshed `polypurs` and `flake.lock`, and pinned 29 newly migrated idiomatic PHP 8 `phpurs-*` libraries (including `declare(strict_types=1);`, module namespaces, `#[\PhpursExport]`, Euclidean `JS.BigInt` `biDiv`/`biMod`, and clean `Node.FS.Async` arity).
  - Simplified native Go host FFI in `src/Phpurs/Build/Parallel.go` (`ParMapEffectImpl`).

### Fixed

- **Composition identity & pure local combinator LICM (`Compose`, `HoistCafs`):**
  - Recognized `Unsafe.Coerce.unsafeCoerce` and pure `Safe.Coerce.coerce dict` as identity functions in `Phpurs.TastPass.Simplify.Compose` (guarded against self-modules and non-atomic dictionaries), preserving deforestation of `composeImpl` pipelines after PBO capture-propagation updates.
  - Added a sound bottom-up fixpoint (`collectPureLocalFns` / `selectPureLocalPrefix`) in `Phpurs.PhpPass.HoistCafs` to hoist closed, non-recursive, throw-free same-module combinator prefixes into per-call LICM slots inside TCO loops without cross-call static caching or hoisting arbitrary external user modules.
  - Switched `tools/test/bench-guard-config.mjs` from `opcache.jit=1254` to `1253` to avoid a PHP 8.5 AArch64 level-4 tracing JIT side-trace miscompilation on `graph/huffman-tree-1000` while improving `all148` runtime (`~125.8 ms`).

## [1.3.0] - 2026-12-14

### Added

- **New general TAST and PHP-AST optimization passes (`151/151 Stable` on `polypurs`):**
  - Added `Phpurs.TastPass.StaticSpec` (static specialization and non-recursive/recursive HOF specialization), `Phpurs.TastPass.Simplify.ChurchBranch` (multi-consumer Church-encoded branch fusion with escaping fallback), `Phpurs.TastPass.Simplify.RecordBuilder` (zero-copy record builder fusion), and `Phpurs.PhpPass.TcoRecordOpt.CloneScalarize` (cloned record scalarization in TCO loops), along with general loop/effect improvements across `CountedEndoFusion`, `StateFusion`, `BranchClean`, and `EffectLoops`.
  - Promoted all 5 `2000`-scale benchmarks (`optics/profunctor-lens-2000`, `mtl/tagless-appm-2000`, `rowtolist/record-codec-2000`, `variant/open-dispatch-2000`, `fold/existential-stream-2000`) to `Stable`: **`234.32 ms`** total across all **151/151** benchmarks (**`0.69×` vs `purs` JS**, `G/JS = 0.37×`, `9.36×` vs C `-O3`, `μ/C = 69.47×`, `Q₄/C = 525.29×`, `1.45×` faster than `purs` JS and `1.41×` faster than hand-written imperative PHP).

### Changed

- **End-to-end compile-time optimization (`b8x`, 2,711 modules):**
  - Eliminated quadratic complexity in PHP printing (`localExactInfo`, 20.6× faster `print`), output reachability (`Selection.reachableFrom`, 28× faster `finalize`), `PhpPass` AST traversals (`anyLocalChild`/`allLocalChild`/`foldlLocalChildren`, leaf-preserving `mapChildren`, conditional `BranchClean` second pass), `TastPass` scope unwrapping, PBO (`hasLocalRecFast`, shrink-or-chunk threshold, monomorphic `TypeSubstitution`), and native v2 cache serialization (single-pass `encodeAndHashImpls`, consolidated `meta-index-v4.bin` with compaction threshold, `disk-stat-v1.bin` stat cache, parallel FFI reads and lazy namespace scanning).
  - End-to-end `b8x` compilation (cold + 3 incremental scenarios): **`12.22 s`** in Release (`0.25×` vs `purs → JS`, `0.29-0.30 s` 1-file entry edits, `2.00 s` shared-utility edit) and **`5.42 s`** in `--dev` (`0.11×` vs `purs → JS`, `0.26-0.27 s` 1-file entry edits, `0.30 s` shared-utility edit).
- **Pinned toolchain and ecosystem refresh:**
  - Updated pinned `purescript-backend-optimizer`, `mu` (arbitrary-precision type-level `Int`, `Reflectable` instances, WTF-8 surrogates), `gopurs 1.4.0`, `polypurs`, `flake.lock`, and all 33 public `phpurs-*` libraries (each with clean FFI and GitHub Actions CI).
  - Dropped legacy `purs-backend-es` leftovers and synchronized all README charts and compiler documentation.

### Fixed

- **JS vs Native cross-host parity in `PhpPass.Pipeline` & `BranchClean`:**
  - Removed host-dependent `Phpurs.PhpPass.Pipeline.refEq` FFI in favor of the explicit boolean change mask `TailInline.optimizePostCleanChanged`, and moved `cseBlock` ahead of `lowerAdtSwitches` so multi-constructor ADT switches on property accesses lower deterministically to `switch ($__cse_0::class)` on pass 1 across both JS and Native Go hosts.
- **Compiler & Nix correctness fixes:**
  - Fixed binder identity preservation across `StaticSpec`/`Simplify` beta-reduction, empty-separator `String.split`, WTF-8 surrogate handling, Spago lock version ranges, and removed the legacy `Bench` module blacklist from `HoistCafs` in favor of a general non-nullary stdlib purity rule.
  - Fixed default Nix package builds (`flake.nix`) to compile the JS host with prebuilt `purs-0.15.16` and wire `mainWithToolchain`.

## [1.2.1] - 2026-12-11

### Added

- **Composer + FFI runnable example (`examples/composer-ffi`):** zero-Spago-dependency PureScript project calling `league/commonmark` (pure Markdown-to-HTML FFI) and `amphp/amp` (`Amp\async`, `Amp\delay`, `Amp\Future\await` on Revolt Fibers) via a standard root `composer.json` with automatic `vendor/autoload.php` resolution.

### Fixed

- **Bundle startup ordering before top-level CAF initializers:** `main.bundle.php` (`Phpurs.Printer.EntryPoint.printBundleFile`) now runs Composer autoloading and `set_exception_handler` *before* module namespaces execute, matching `main.mod.php` so top-level pure constants calling Composer classes work identically in modular and `--bundle`/`--bundle-only` modes.
- **PHP `use`-alias resolution in compile-time Composer diagnostics:** `Phpurs.Foreign.PhpScanNamespaces` now resolves relative qualified references starting with imported `use` aliases (such as `use Amp\Future; Future\await(...)` or `use Foo\Bar as Baz; Baz\qux()`), eliminating false-positive `MissingComposerDependency` warnings.

## [1.2.0] - 2026-12-11

### Added

- **Zero-Composer DX for pure PureScript projects (including `Aff` and `UUID`):**
  - `phpurs-aff` now ships a pure-PHP Fiber micro-scheduler (`\PhpursEventLoop`) used automatically when `\Revolt\EventLoop` is not loaded, while seamlessly delegating to `\Revolt\EventLoop` whenever Revolt or Amp v3 is installed via Composer (zero class collisions, zero double event loops, zero `srx` `AffOperations` regression).
  - `phpurs-uuid` now uses a pure PHP 8 RFC 4122 (v3/v4/v5 + validation) implementation with no `symfony/uid` dependency; unused `composer.json` manifests were removed across `phpurs-*` libraries and `phpurs-starter`.
  - Generated entrypoints (`EntryPoint.purs`) and `RuntimeFfi.purs` (`__AFF__`/`__SPAWN__`) automatically drain `\Revolt\EventLoop::run()` when loaded or `\PhpursEventLoop::run()` otherwise.
- **Compile-time and runtime Composer diagnostics:**
  - Added read-only `Phpurs.Build.ComposerDiagnostics` and `Phpurs.Foreign.PhpScanNamespaces` emitting `MissingComposerAutoload`, `MissingComposerPackage`, and `MissingComposerDependency` warnings during compilation (supporting `--strict`, `--censor-codes`, and `spago.yaml` `censorProjectWarnings`, while ignoring `class_exists`/`function_exists`-guarded namespaces, PHP built-ins, and compiled PureScript modules).
  - Enhanced generated `set_exception_handler` in `EntryPoint.purs` with actionable Composer hints for missing PHP classes, interfaces, traits, and namespaced functions.
- **Native Go v2 persistent module cache and 17× faster large-project compilation:**
  - Implemented sectioned binary v2 persistent module cache (`Phpurs.Build.CacheBin`, `Phpurs.Build.NativeCache`) with per-section SHA-256 verification and PBO `BuildObservation` early-cutoff reuse, lazy `mu` CoreFn stubs (`phpurs-stubs-v1.bin`), fast Spago scope discovery (`spago-fast-v1.json`), and hot compile-time pass optimizations.
  - On the 2,711-module `b8x` benchmark (cold + 3 incremental scenarios), total end-to-end compilation dropped from `213.55 s` to **`12.50 s`** in Release (`0.26×` vs `purs → JS`, **3.9× faster**) and from `21.68 s` to **`5.42 s`** in `--dev` (`0.11×` vs `purs → JS`, **8.9× faster**, faster than Iris `9.80 s`), with `0.33 s` 1-file incremental rebuilds.

### Changed

- **Standard single root `composer.json` (removal of `output/composer.json` / `phpurs/lib-deps`):**
  - Removed `ComposerMerge` (`output/composer.json` / `phpurs/lib-deps` path-repository plumbing). Projects that use external PHP SDKs (Amp v3, `thesis/amqp`, `aws/aws-sdk-php`, etc.) now declare them directly in a standard root `composer.json`.
  - **Migration note:** if your project's root `composer.json` previously contained `"phpurs/lib-deps": "@dev"` and `{ "type": "path", "url": "output" }`, remove those entries and require any needed PHP SDKs directly (for example `composer require amphp/http-client`).
- **Reliable autoloader resolution in generated entrypoints:**
  - Entrypoints now compute the true POSIX relative path from `--output/<Main>` to `vendor/autoload.php` (fixing nested `--output build/php` and sibling/absolute output directories) instead of hardcoding `../../vendor/autoload.php`.
  - Passing an explicit `--autoload-path <path>` now fails immediately at startup on `STDERR` (`exit(1)`) if the file is missing.

### Fixed

- **Go host FFI hygiene:** removed all `gopurs_runtime` internal leaks across all Go host FFI files under `src/` and added a permanent `go-ffi-leak` check to `npm run check:conventions`.

## [1.1.1] - 2026-12-10

### Fixed

- **Native Go host JSON escaping & concurrency:**
  - Disabled Go HTML escaping (`SetEscapeHTML(false)`) in `ComposerMerge.go`, `OutputManifest.go`, `CacheKey.go`, and `Profile.go` so `composer.json` constraints such as `>=8.4` are serialized verbatim instead of `\u003e=8.4`.
  - Fixed `MuHost` async output writer mutex race and abandoned-channel goroutine leak, `WriteColdCache` lock-gap race, `isTastCorefnFile` null check, and JS/Go parity on `expandGlobs` (multi-segment `**`, symlinks) and chunked `codePointsToString`.
- **CLI & watch ergonomics:**
  - Fixed CLI option parsing to preserve paths with spaces (`--output "my dir"`, `--ffi="my ffi"`), support `--flag=val` uniformly, and reject missing flag values or unknown `-*` flags cleanly.
  - Wired `spago.yaml`'s `package.build.censorProjectWarnings` into compile-time PHP FFI warning suppression.
  - Fixed `--watch` mode to watch local source directories so newly added `.purs`/`.php` files trigger rebuilds, and fixed `cache.load` build profiling spans.
- **Compiler soundness across `TastPass`, `CodeGen`, `PhpPass`, and `Printer`:**
  - Fixed `Simplify` `Tuple` identity collapse, `OrdDeforest` / `LetRecLift` fresh-level capture, `Hoist` scrutinee equality check, `Common.Names` prefix casing, and `refEq` preservation on 0-rewrite scans.
  - Fixed `CodeGen` shadowing across all 53 loop-binding sites, 6 `nextId` reuse hazards, `Data.Traversable.traverseArrayImpl` effect recognition, `UnconsDeforest` opaque-effect execution and closure escapes, `STArrayEscape` `inEff` / `UncurriedApp` guards, implicit effect-closure context reset, `Record.Unsafe` `safeName` in `PhpRaw`, `UncurriedApp` TCO arity check, constructor qualification for modules containing `_`, quoted record keys in `FoldScalar`, 1-arm `isMaybeApply` default guard in `Traverse`, `Iterators` `wasDefer` bypass, and `Printer` `PhpUnset` `safeName`.
  - Fixed `PhpPass` bugs in `ArrayRefs` (`PhpSwitch` default, `Ownership`, `Fixpoint`), `EffectDirect` (`Map.union` order, `PhpSwitch`), `HoistCafs` (`??`, `PhpMatch`, pre-loop static CAFs, dead-label guard), `StArrayHoist` (`PhpSwitch` and `\is_*` predicates), `OrdSpec`, `PropPromote`, `ReturnUnbox`, `ScalarInduction`, `BranchClean`, and `TcoRecordOpt`.

### Changed

- **Faster native compilation & leaner packaging:**
  - Reduced cold `AppWip` (293 modules) native compilation time by ~22% in Release (`1,735 ms`) and ~25% in `--dev` (`762 ms`) via compile-time pass optimizations (`DictLift`, `JoinPoint`, `Effects`, `PartialBindings`, `StArrayHoist`, `TailInline`, `ReturnUnbox`).
  - Reduced standalone `bin/phpurs.js` bundle size (`5.85 MB` -> `5.67 MB`), dropped unused `bin/phpurs` from the npm tarball, and added the disposable "Try it and delete it (no global install)" section to `README.md`.
- **Full codebase, test, tooling, and documentation maintainability overhaul:**
  - Eliminated all compiler warnings (`0 warnings, 0 errors` across 707 modules), decomposed `MuHost`, `SpagoSources`, `Foreign`, `Printer`, `TastPass`, `CodeGen`, and `PhpPass` into clean layered modules with shared `Phpurs.Hash`, `Phpurs.PhpAst.Analysis`, `Phpurs.TastPass.Common.Scope`, `Phpurs.CodeGen.TcoHelpers`, `Phpurs.CodeGen.Pipeline`, and `Phpurs.PhpPass.Pipeline`, and rewrote `PurmetaBudget` / `RewriteLimit` in pure PureScript.
  - Reorganized `tests/codegen/` into 6 compiler-layer suites (`tast/`, `codegen/`, `phppass/`, `printer/`, `cli/`, `ffi/`; 80 suites, 307 `node:test` tests), hardened convention/doc/toolchain checks, and aligned all 58 Markdown docs.

## [1.1.0] - 2026-12-10

### Added

- **Compile-time PHP FFI diagnostics (`MissingPhpFfiModule`, `MissingPhpFfiExport`):**
  - Reports missing `.php` FFI files and missing top-level exports in idiomatic `.php` files during compilation (with a grouped `phpurs-<pkg>` port hint whenever a Spago package ships `.js` FFI without `.php`).
  - Integrates with `--strict` (fails the build on uncensored FFI warnings) and `--censor-codes` while preserving demand-driven runtime semantics by default.
- **Friendly missing-project guidance:** running `phpurs` in a directory without `spago.yaml`, `--sources`, or pre-generated `output/` now points directly to `phpurs init <dir>` and `phpurs --help`.
- **General optimization pipeline (`Waves 13-25`, `146/146 Stable`):**
  - **Runtime (`polypurs`, PHP 8.5 JIT):** `215.60 ms` total (`0.67× /JS`, `G/JS = 0.46×`, `8.73× /C`, `1.48×` faster than hand-written imperative PHP and `10.2×` faster than hand-written FP PHP across all 146 benchmarks).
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
  - Pinned toolchain & library manifest (`bootstrap-sources.json` pinning `purs-tast`, `pbo`, `mu`, `gopurs 1.3.0`, `polypurs`, and 33 public `phpurs-*` libraries), parallel fetcher (`tools/fetch-phpurs-libs.mjs`), and sibling library test runner (`tools/run-library-tests.mjs`, 11/11 suites).
  - Two-layer CI benchmark & compile-time guardrail (`tools/ci-benchmark-guard.mjs`) running `polypurs` `AppAll` (**143/143** exact oracles, `--profile-build` deterministic invariants, structural codegen sentinels, and runner-calibrated compile/runtime anti-explosion ceilings with GitHub Step Summaries).
  - `1.0` governance & reproducibility docs (`docs/publication-scope.md`, `docs/release.md`, `docs/benchmark-protocol.md`, `docs/nix.md`) and version-sync checker (`tools/sync-docs.mjs`).
- **Full `146/146` benchmark coverage & cold compilation benchmarks (`polypurs`):**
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
