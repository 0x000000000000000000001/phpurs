# CLI reference

`phpurs` compiles PureScript projects directly to typed PHP 8.4+ using its embedded `mu` frontend and `purescript-backend-optimizer`.

All value flags accept both `--flag value` and `--flag=value` (preserving spaces inside path values). Unknown `-*` flags fail immediately with exit code `1`.

## Commands

```bash
phpurs [options]                                  # Compile PureScript to PHP
phpurs init [dir] [--force]                       # Scaffold a runnable starter project
phpurs daemon <start|stop|status> [--socket path] # Manage the opt-in build daemon
phpurs --version                                  # Print version and exit
phpurs --help                                     # Print usage summary and exit
```

## Subcommand: `phpurs init`

```bash
phpurs init [dir] [--force]
```

Creates a zero-dependency starter project (`spago.yaml`, `src/Main.purs`, `src/Main.php`, `.gitignore`).

- `dir`: destination directory (defaults to the current working directory).
- `--force`: overwrite existing starter files instead of failing on conflict.

## Subcommand: `phpurs daemon`

```bash
phpurs daemon start [--socket <path>]   # Start the persistent build daemon in the background
phpurs daemon status [--socket <path>]  # Print PID, uptime, request count, cached workspaces (exits 1 if stopped)
phpurs daemon stop [--socket <path>]    # Stop the daemon and unlink its Unix socket
```

The build daemon is **strictly opt-in** (zero background processes are started unless `--daemon` or `PHPURS_DAEMON=1` is explicitly requested). It keeps warm workspace snapshots, `mu` in-memory interfaces, `externs.pack` buffers, and worker thread pools across builds while preserving byte-for-byte parity with cold CLI builds.

- Auto-starts detached on the first `phpurs --daemon ...` (or `PHPURS_DAEMON=1`) invocation.
- Falls back transparently to local in-process compilation when Unix sockets are unavailable (for example Windows native or the Node.js host `bin/phpurs.js`).
- Retains up to 4 workspaces in memory (LRU) and exits automatically after 30 minutes of inactivity (configurable via `PHPURS_DAEMON_IDLE_SECS`; `0` disables).
- Default socket path: `/tmp/phpurs-daemon-<uid>-<exe-hash>.sock` (keyed on the compiler binary's path, size, and mtime so upgrading `phpurs` never collides with an older daemon).

## Output and entrypoint flags

| Flag | Default | Description |
| --- | --- | --- |
| `--main <Module>` | auto-discover | Entry module name. When specified, validates that `<Module>` exports `main`, enables reachability tree-shaking, and generates `output/<Module>/main.mod.php`. When omitted, auto-discovers every loaded module exporting `main` (or keeps all loaded modules if none export `main`). |
| `--output <dir>` | `output` | Directory for emitted PHP modules, `runtime.php`, and build caches. |
| `--bundle` | off | Emit both modular PHP files and a single-file `output/<Module>/main.bundle.php`. |
| `--bundle-only` | off | Emit only `output/<Module>/main.bundle.php` without per-module PHP files. |
| `--dev` | off | Fast development profile: skips cross-module PBO inlining and optional PHP optimization passes while keeping TCO and separate incremental caches. Mutually exclusive with `--release`. |
| `--release` | on (default) | Optimized release profile. Mutually exclusive with `--dev`. |
| `--daemon` | off | Route the build through the opt-in persistent build daemon (auto-starts detached if needed; transparent local fallback if unavailable). Mutually exclusive with `--no-daemon` and `--watch`. |
| `--no-daemon` | off | Force local in-process compilation (overrides `PHPURS_DAEMON=1`). Mutually exclusive with `--daemon`. |
| `--socket <path>` | auto | Custom Unix socket path for `--daemon` or `phpurs daemon <start\|stop\|status>`. |
| `--watch` | off | Foreground watch mode (zero daemon): watches `.purs`, `.php` FFI, and manifests, rebuilds incrementally on change, and exits `0` on `Ctrl+C`/`SIGTERM`. |
| `--autoload-path <path>` | auto (`vendor/autoload.php`) | Composer `autoload.php` path required at the start of generated entrypoints. When omitted, entrypoints compute the relative path to `vendor/autoload.php` from `--output` and load it if present. When passed explicitly, startup fails immediately with an error if the file is missing. |
| `--ffi <dir>` | none | Additional directory searched for `<Module>.php` FFI files. |

## Frontend and source discovery flags

When `spago.yaml` exists in the current directory and `--from-corefn` is not set, `phpurs` automatically runs its embedded `mu` frontend in Spago mode.

| Flag | Description |
| --- | --- |
| `--spago` | Explicitly discover sources from `spago.yaml` / `spago.lock` via embedded `mu`. |
| `--spago-test` | Include `test/**/*.purs` and test dependencies from `spago.yaml` / `spago.lock`. |
| `--spago-package <name>` | Select a single package in a multi-package Spago workspace. |
| `--sources <glob>` | Compile explicit `.purs` file(s) or glob patterns via `mu` (repeatable). |
| `--from-corefn` | Read pre-generated TAST `corefn.json` files from `--output` instead of running `mu`. |
| `--emit-tcorefn` | Also write `output/<Module>/corefn.json` alongside the in-memory `mu` IR. |
| `--force` | Bypass `.mu-cache` and recompile all modules from scratch. |

## Diagnostics, optimizer, and cache flags

By default, stderr shows only `[phpurs] backend total` (plus any warnings/errors, and `[phpurs] cache:` when the module cache is active). Pass `--verbose` or `--profile-build` to print detailed sub-phase timings (`mu:`, `mu frontend:` / `load TAST + sort:`, `prepare:`, `optimize + emit:`, `finalize:`).

| Flag | Default | Description |
| --- | --- | --- |
| `--strict` | off | Fail compilation on compiler warnings and uncensored FFI/Composer warnings (`MissingPhpFfiModule`, `MissingPhpFfiExport`, `MissingComposerAutoload`, `MissingComposerPackage`, `MissingComposerDependency`). |
| `--censor-codes <csv>` | none | Comma-separated warning codes to silence (repeatable; merged with `package.build.censorProjectWarnings` in `spago.yaml`; supports `MissingPhpFfiModule`, `MissingPhpFfiExport`, `MissingComposerAutoload`, `MissingComposerPackage`, `MissingComposerDependency`, or `all`). |
| `--json-errors` | off | Emit compiler diagnostics in PureScript-compatible JSON format. |
| `--rewrite-limit <int>` | `10000` | Maximum PBO optimizer rewrite iterations per top-level binding (see [Optimizer diagnostics](optimizer-diagnostics.md)). |
| `--no-cache` | off | Disable the PHP module cache (see [Module cache](cache.md)). |
| `--purmeta-cache-mib <int>` | `64` | Cap the PBO `.purmeta` decoded-implementation LRU budget in MiB (`0` trims at each module boundary; see [Purmeta profile](purmeta-profile.md)). |
| `--profile-build` | off | Emit structured phase timing JSON and sub-phase timings on stderr (see [Build profile](build-profile.md)). |
| `--profile-purmeta` | off | Report PBO `.purmeta` cache hit/miss statistics (see [Purmeta profile](purmeta-profile.md)). |
| `--verbose` | off | Print per-module codegen diagnostics and detailed sub-phase timings. Mutually exclusive with `-q`/`--quiet`. |
| `-q`, `--quiet` | off | Suppress progress and timing diagnostics on stderr (errors, warnings, and `--json-errors` remain). |
| `-v`, `-V`, `--version` | - | Print `phpurs <version>` and exit. |
| `-h`, `--help` | - | Print usage summary and exit. |

## Environment variables

| Variable | Effect |
| --- | --- |
| `PHPURS_DAEMON=1` | Opt-in automatic daemon routing for cached builds (ignored when `CI` is set or `--no-daemon` / `--watch` / `--no-cache` / `--from-corefn` is passed). |
| `PHPURS_DAEMON_SOCKET` | Override the default Unix socket path used by `--daemon` and `phpurs daemon`. |
| `PHPURS_DAEMON_IDLE_SECS` | Idle auto-shutdown timeout in seconds for the build daemon (default `1800` = 30 minutes; `0` disables idle shutdown). |
| `PHPURS_JS=1` | When running via the `bin/phpurs` wrapper script in a source checkout, force the Node.js host (`bin/phpurs.js`) instead of `bin/phpurs-native`. |
| `PHPURS_JOBS` | Cap worker concurrency for parallel CoreFn input loading and native Go worker pools (positive integer). |
| `GOPURS_JOBS` | Legacy fallback for `PHPURS_JOBS` when capping CoreFn input-loading concurrency (`PHPURS_JOBS` takes precedence when both are set). |
| `GOGC`, `GOMEMLIMIT` | Optional Go garbage-collector overrides for `bin/phpurs-native` (tuned defaults are applied in `src/Main.go` when unset). |

## Exit codes

- `0`: Compilation or command succeeded.
- `1`: Invalid CLI flags, compiler/type error, FFI validation error, uncensored warning under `--strict`, or I/O failure.
