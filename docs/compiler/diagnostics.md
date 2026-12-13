# Diagnostics, emission lifecycle, and caching

## Missing foreign exports

A missing PHP FFI file, an empty source, and an absent key in a legacy `$exports`
table all produce the same demand-time `RuntimeException`:
`Missing PHP FFI export: Module.Name.export`. Export lookup uses
`array_key_exists`, not `isset`, so an explicitly exported `null` is a valid
value rather than a missing binding.

- **Foreign `Func` bindings** retain their native wrapper, argument/result checks,
  and curry fallback. Referencing the function or holding an unsaturated partial
  application does not demand the missing implementation; a saturated call raises
  the diagnostic after entry argument checks.
- **Other foreign bindings** (raw `FnN`, `Effect`, and unannotated values) keep
  their raw PHP representation in `$GLOBALS` when present and omit the slot when
  absent. Generated reads use `($GLOBALS[key] ?? qualifiedGetter())`, where the
  getter distinguishes a real `null` from an absent slot and throws only for
  absence without forcing an action or adding a scalar check.
- **Arity-table marker:** `Phpurs.PhpAst.foreignValueArity` (`-1`) travels in the
  per-module arity map (including across cache hits). Ordinary positive/zero
  arities keep their usual meaning, and arity-zero PureScript globals do not get
  foreign getters.

Compilation and module loading do not eagerly reject missing foreign exports:
unused declarations and untaken branches are allowed. When compiling PureScript
source files, `Phpurs.Build.FfiDiagnostics` still emits compile-time warnings
for missing `.php` FFI files (`MissingPhpFfiModule`, including a `phpurs-<pkg>`
port hint when a sibling `.js` file exists under `.spago/`) and missing exports
in idiomatic `.php` files (`MissingPhpFfiExport`). Pass `--strict` to turn
uncensored FFI warnings into build errors, or silence codes via `--censor-codes`
or `package.build.censorProjectWarnings` in `spago.yaml`. An initializer that
actually reads a missing value counts as a demand when its module is selected.
Handwritten PHP accessing `$GLOBALS` directly bypasses generated value getters.
See [`missing-ffi.mjs`](../../tests/codegen/ffi/missing-ffi.mjs),
[`ffi-diagnostics.mjs`](../../tests/codegen/cli/ffi-diagnostics.mjs), and the
[missing-FFI audit](../../audit/2026-10-06/missing-ffi/report.md).

## Module selection, FFI lookup, and Composer roots

After loading inputs, `Main.Selection` keeps the union of CoreFn import closures
rooted at the requested main module(s), or every exported main when `--main` is
omitted (keeping all loaded modules only when no main exists). Explicit `--main`
targets are validated before module emission. Only selected modules are captured
for FFI, keyed in the cache, optimized, translated, printed, and written.

During preparation, `Main.Prepare` calls `Phpurs.Build.PackagePaths.resolvePackagePaths`
once per build to produce separate `ffiRoots` and `composerRoots` arrays scoped
to the build's working directory and `--ffi` option:

- **`findForeignFile`** checks the adjacent `.php` file first, then each root in
  `ffiRoots` (Spago packages, optional `--ffi`, project directory) trying
  `src/Foo/Bar.php`, `src/Foo.Bar.php`, and `Foo.Bar.php`. Candidate paths are
  lexically normalized and deduplicated; no recursive directory scan occurs.
  Modules with no foreign declarations skip FFI file probes altogether.
- **`Phpurs.Build.ComposerDiagnostics.checkComposerDiagnostics`** receives
  `composerRoots` (Spago and FFI roots plus roots inferred from all loaded
  module paths), the project root `composer.json`, `vendor/composer/installed.json`,
  and captured `.php` FFI sources (scanned via
  `Phpurs.Foreign.PhpScanNamespaces.extractExternalNamespacesFromTokens`). It is
  strictly read-only (never generates `output/composer.json`) and emits
  compile-time warnings (`MissingComposerAutoload`, `MissingComposerPackage`,
  `MissingComposerDependency`) that respect `--strict`, `--censor-codes`, and
  `spago.yaml` `censorProjectWarnings`. See
  [`composer-dx.mjs`](../../tests/codegen/cli/composer-dx.mjs).

## Output emission and ownership manifest

CLI mode flags control active output families (`emitModules`, `emitBundle`):

- Default modular mode emits `<Module>/index.php`, `runtime.php`, and
  `<Main>/main.mod.php` (`printPhpFile false`).
- `--bundle` enables both modular and bundle output (`printPhpFile true`).
- `--bundle-only` enables `emitBundle` and disables `emitModules`, preserving any
  previously emitted modular files. With an explicit `--main`, it emits
  `<Main>/main.bundle.php`; without one, it emits a per-main bundle plus
  `bundle.php` for the union of all main closures.

All PHP write sites (`index.php`, `main.mod.php`, `main.bundle.php`, `runtime.php`,
and `bundle.php`) go through `Phpurs.Build.OutputManifest.writeOutput` (or
`Phpurs.Build.FileEmission.mkdirAndWriteIfChanged` + `rememberOutput` on the
parallel Go path) backed by `Phpurs.Build.FileEmission.writeTextFileIfChanged`:

- Generated text is UTF-8 encoded and compared byte-for-byte with any existing
  file. Equal bytes preserve the file and its mtime; only `ENOENT` counts as a
  missing file, and all other read/write errors propagate.
- After entrypoints finish, `OutputManifest.finalizeOutputs`
  reconciles recorded paths against `<outputDir>/.phpurs-outputs.json`. In active
  families, obsolete files are deleted only when their current SHA-256 still
  matches the manifest; user-modified files, untracked files, symlinks, and
  disabled families are preserved.

See the [output lifecycle contract](../cache.md#output-lifecycle-and-main-selection).

## Persistent module cache

- **Node.js host (`bin/phpurs.js` via `tools/build/bundle.mjs`)**: enables the
  persistent on-disk module cache under `<outputDir>/.phpurs-cache/v1` by
  default; `--no-cache` bypasses all reads and writes. Direct development imports
  via `Main.main` disable cache hooks unless explicit hooks are passed to
  `Main.mainWithCache` or a toolchain identity to `Main.mainWithToolchain`.
- **Native Go host (`bin/phpurs-native`)**: `Phpurs.Build.ModuleCache` reports
  `NativeCacheSupported() = true` and `PersistentCacheSupported() = false`
  (`src/Phpurs/Build/ModuleCache.go`, selecting the v2 native cache instead of
  the v1 JS store). Incremental frontend caching uses
  `.mu-cache` (with `spago-fast-v1.json` fast-scope discovery and
  `phpurs-stubs-v1.bin` lazy CoreFn stubs), and backend module states live under
  `<outputDir>/.phpurs-cache/v2` with per-section SHA-256 verification and PBO
  `BuildObservation` early-cutoff reuse. Each build reports
  `[phpurs] cache: N hits, M misses, S stores` on stderr unless `--no-cache` or
  `--quiet` is passed.

When caching is active:

- `Phpurs.Build.Inputs` captures and hashes CoreFn and FFI bytes once per build.
- `Phpurs.Build.CacheKey` supplies the pure v1 content-addressed key planner
  (including `devMode` and a prefix chain over preceding modules' directives,
  globals, and arities).
- `Phpurs.Build.Cache` connects the key plan to `Phpurs.Build.ModuleCache`, which
  persists the `BackendModule`, local arities, and printed PHP in a versioned,
  checksummed entry with atomic replacement (on hosts where disk caching is
  supported) and/or in-memory during `--watch`.
- `Phpurs.Build.ModuleState.publishModuleState` publishes fresh and restored
  modules in identical order. Incomplete, duplicate, or unsupported plans disable
  caching cleanly for that invocation and fall back to normal compilation.

See the full [cache contract](../cache.md).

## Purmeta profiling and memory budget

- `--profile-purmeta` (`Phpurs.Build.PurmetaProfile`) brackets optimization and
  emission with PBO's cache counters and emits one JSON report to stderr (even on
  failure). Pass `--no-cache` when measuring full PBO optimization, because
  PHPurs module-cache hits skip PBO lookups while still republishing `.purmeta`.
- `--purmeta-cache-mib N` (pure PureScript parser in
  `Phpurs.Build.PurmetaBudget`) overrides PBO's default 64 MiB LRU budget for
  decoded implementations (`0` flushes RAM at each module boundary while allowing
  within-module reuse). `Phpurs.Build.PurmetaBudget` always restores and trims to
  the previous budget on success, failure, or cancellation (after capturing any
  profile) and does not partition module-cache keys.
- PBO's `.purmeta` scratch directory lives under the working directory and resets
  its active-build membership on each invocation.

See [purmeta-profile.md](../purmeta-profile.md) and
[purmeta-storage.md](../purmeta-storage.md) for full details.
