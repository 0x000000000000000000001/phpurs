# Compiler host FFI boundaries

This page documents the host primitives invoked by the compiler itself. Every
host FFI module under `src/` provides matching companion files:

- a **`.js`** implementation for the Node.js host (`bin/phpurs.js`), and
- a **`.go`** implementation for the standalone native Go host (`bin/phpurs-native`).

The PureScript module's `foreign import` signatures define the shared contract
across both hosts: data conversion, filesystem/OS access, parallelism, and
host-specific utilities.

## Principles

- PureScript values cross as curried functions; callbacks must not be retained
  past a call without an explicit lifecycle contract.
- Validation failures return `Either` when the signature allows it. Caches and
  Composer manifests ignore malformed/missing entries per the table below; all
  other I/O errors propagate to the caller.
- Buffers and serialized payloads are treated as immutable byte sequences, never
  as shared mutable objects.
- No internal TAST or PBO type is exposed as a PHP API; the module cache
  serializes only a validated data graph.

## Generated output root

The emitted PHP tree is separate from `src/`: `runtime.php` sits at the output
root, modules live at `<Module.Name>/index.php`, entrypoints at
`<Main>/main.mod.php` or `<Main>/main.bundle.php`, and optional combined bundles
at `bundle.php`. `runtime.php` defines `PHPURS_ROOT` and `phpurs_root()`, both
resolving to the directory containing `runtime.php` (`__DIR__` at definition
time). A file may call `phpurs_root()` only after requiring `runtime.php`;
entrypoints execute before that require and keep `__DIR__`-relative paths.

For the stable generated PHP runtime ABI, see [ffi-contract.md](ffi-contract.md).

## Host FFI modules

All 20 compiler host FFI modules provide paired `.js` and `.go` companions next
to their `.purs` wrapper:

| Host FFI (`src/...`) | PureScript wrapper | Inputs / outputs | Error behavior |
| --- | --- | --- | --- |
| `Main.{js,go}` | `Main` | CLI argv, non-zero process exit, native host toolchain identity | Exits process on `exitFailure`; pure reads otherwise |
| `Phpurs/Build/CacheKey.{js,go}` | `Phpurs.Build.CacheKey` | Cache context, inputs, dependencies, deterministic SHA-256 keys | `Either String` for invalid cwd, input, or dependency |
| `Phpurs/Build/ComposerMerge.{js,go}` | `Phpurs.Build.ComposerMerge` | Output directory and package roots; writes merged `composer.json` | Missing, unreadable, or malformed manifests ignored; write errors propagate |
| `Phpurs/Build/FileEmission.{js,go}` | `Phpurs.Build.FileEmission` | Target path, UTF-8 text, byte-exact conditional write | `ENOENT` treated as missing; other read/write errors propagate |
| `Phpurs/Build/Inputs.{js,go}` | `Phpurs.Build.Inputs` | Paths, concurrency, raw byte capture and SHA-256 hashing | File-system errors propagate; no business validation |
| `Phpurs/Build/Metrics.{js,go}` | `Phpurs.Build.Metrics` | Monotonic high-resolution clock | Pure/infallible |
| `Phpurs/Build/ModuleCache.{js,go}` | `Phpurs.Build.ModuleCache` | Module states, serialization, checksums, atomic file replacement | `Nothing` on read or `false` on write for corrupt data or I/O errors |
| `Phpurs/Build/OutputManifest.{js,go}` | `Phpurs.Build.OutputManifest` | Output ownership tracking, `.phpurs-outputs.json`, obsolete cleanup | Invalid manifest entries ignored; I/O errors propagate |
| `Phpurs/Build/PackagePaths.{js,go}` | `Phpurs.Build.PackagePaths` | Spago/FFI root discovery and normalized candidate lookups | File-system errors propagate |
| `Phpurs/Build/Parallel.{js,go}` | `Phpurs.Build.Parallel` | Worker pools, futures, parallel map, mkdir+conditional write (goroutines on Go, sequential on JS) | Worker errors stored and rethrown at `awaitJob` / `awaitFuture`; I/O errors propagate |
| `Phpurs/Build/Profile.{js,go}` | `Phpurs.Build.Profile` | Build profile collector, nested spans, phase counters, JSON report | Failing actions close their span as `failed` and rethrow |
| `Phpurs/Build/PurmetaBudget.{js,go}` | `Phpurs.Build.PurmetaBudget` | PBO decoded-implementation LRU memory budget (MiB) | `Either String` for missing/invalid value; always restores previous budget |
| `Phpurs/Build/RewriteLimit.{js,go}` | `Phpurs.Build.RewriteLimit` | PBO per-binding rewrite iteration guard | `Either String` for missing/invalid value |
| `Phpurs/Build/Watch.{js,go}` | `Phpurs.Build.Watch` | Foreground mtime/size source polling and `SIGINT`/`SIGTERM` handling | Missing files treated as empty snapshot; signals settle cleanly as `false` |
| `Phpurs/CodeGen/Pipeline.{js,go}` | `Phpurs.CodeGen.Pipeline` | Pointer/reference identity (`refEq`) for pass change tracking | Pure, no errors |
| `Phpurs/Foreign/PhpScan.{js,go}` | `Phpurs.Foreign.PhpScan` | Fast UTF-16/byte length, code-unit indexing, and safe slicing for PHP scanning | Pure, out-of-bounds clamped or `-1` |
| `Phpurs/Frontend/MuHost.{js,go}` | `Phpurs.Frontend.MuHost` | Embedded `mu` filesystem, `.mu-cache`, source, and host capabilities | Reads/writes return structured results; missing probes return absent |
| `Phpurs/PhpAst/FreeVars.{js,go}` | `Phpurs.PhpAst.FreeVars` | Immutable `TcoExpr` free-variable memoization (`WeakMap` on JS, pointer map on Go) | Callback errors propagate |
| `Phpurs/PhpAst/Names.{js,go}` | `Phpurs.PhpAst.Names` | PHP identifier and case-preserving function-name mangling | Pure, no errors |
| `Phpurs/Printer/Expr.{js,go}` | `Phpurs.Printer.Expr` | PHP string escaping and 32-bit signed integer conversions | Pure, no errors |

## Error coverage

Host FFI error paths and parity are exercised by:

- `tests/codegen/cli/cache-key.mjs` and `tests/codegen/cli/cache-cli.mjs` — cache
  keys, manifests, corrupt cache recovery, and cleanup;
- `tests/codegen/cli/build-profile.mjs` — phase spans, cancellation, and failure
  propagation;
- `tests/codegen/cli/purmeta-budget.mjs` and `tests/codegen/cli/rewrite-limit.mjs`
  — numeric CLI option parsing and restoration;
- `tests/codegen/cli/composer-merge.mjs` — malformed and missing Composer
  manifests;
- `tests/codegen/ffi/missing-ffi.mjs` and `tests/codegen/ffi/runtime-preamble.mjs`
  — FFI export errors and shared runtime checks;
- `tests/codegen/direct/free-vars.mjs` and `tests/codegen/direct/pipeline.mjs` —
  memoization and pass identity helpers;
- `node tools/check/check-output-identity.mjs hosts` — byte-for-byte parity
  between the `.js` and `.go` host implementations.

Every new compiler host FFI module must provide matching `.js` and `.go`
implementations and document its inputs, outputs, data ownership, and error
behavior here.
