# CLI reference

`phpurs` compiles PureScript projects directly to typed PHP 8.4+ using its embedded `mu` frontend and `purescript-backend-optimizer`.

## Commands

```bash
phpurs [options]              # Compile PureScript to PHP
phpurs init [dir] [--force]   # Scaffold a runnable starter project
phpurs --version              # Print version and exit
phpurs --help                 # Print usage summary and exit
```

## Subcommand: `phpurs init`

```bash
phpurs init [dir] [--force]
```

Creates a zero-dependency starter project (`spago.yaml`, `src/Main.purs`, `src/Main.php`, `.gitignore`).

- `dir`: destination directory (defaults to the current working directory).
- `--force`: overwrite existing starter files instead of failing on conflict.

## Output and entrypoint flags

| Flag | Default | Description |
| --- | --- | --- |
| `--main <Module>` | `Main` | Entry module name. Enables reachability tree-shaking and generates `output/<Module>/main.mod.php`. |
| `--output <dir>` | `output` | Directory for emitted PHP modules, `runtime.php`, `composer.json`, and build caches. |
| `--bundle` | off | Emit both modular PHP files and a single-file `output/<Module>/main.bundle.php`. |
| `--bundle-only` | off | Emit only `output/<Module>/main.bundle.php` without per-module PHP files. |
| `--dev` | off | Fast development profile: skips cross-module PBO inlining and optional PHP optimization passes while keeping TCO and separate incremental caches. Mutually exclusive with `--release`. |
| `--release` | on (default) | Optimized release profile. Mutually exclusive with `--dev`. |
| `--watch` | off | Foreground watch mode (zero daemon): watches `.purs`, `.php` FFI, and manifests, rebuilds incrementally on change, and exits `0` on `Ctrl+C`/`SIGTERM`. |
| `--autoload-path <path>` | auto (`vendor/autoload.php`) | Composer `autoload.php` path required at the start of generated entrypoints. |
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

| Flag | Default | Description |
| --- | --- | --- |
| `--strict` | off | Fail compilation on compiler warnings. |
| `--censor-codes <csv>` | none | Comma-separated warning codes to silence (repeatable). |
| `--json-errors` | off | Emit compiler diagnostics in PureScript-compatible JSON format. |
| `--rewrite-limit <int>` | `10000` | Maximum PBO optimizer rewrite steps per module (see [Optimizer diagnostics](optimizer-diagnostics.md)). |
| `--no-cache` | off | Disable the PHP module cache (see [Module cache](cache.md)). |
| `--purmeta-cache-mib <int>` | unbounded | Cap the PBO `.purmeta` cache budget in MiB. |
| `--profile-build` | off | Emit structured phase timing JSON (see [Build profile](build-profile.md)). |
| `--profile-purmeta` | off | Report PBO `.purmeta` cache hit/miss statistics (see [Purmeta profile](purmeta-profile.md)). |
| `--verbose` | off | Print per-module codegen diagnostics. Mutually exclusive with `-q`/`--quiet`. |
| `-q`, `--quiet` | off | Suppress progress and timing diagnostics on stderr (errors, warnings, and `--json-errors` remain). |
| `-v`, `-V`, `--version` | — | Print `phpurs <version>` and exit. |
| `-h`, `--help` | — | Print usage summary and exit. |

## Environment variables

| Variable | Effect |
| --- | --- |
| `PHPURS_JS=1` | When running via the `bin/phpurs` wrapper script in a source checkout, force the Node.js host (`bin/phpurs.js`) instead of `bin/phpurs-native`. |
| `PHPURS_VERBOSE=1` | Enable verbose diagnostics. |

## Exit codes

- `0` — Compilation or command succeeded.
- `1` — Invalid CLI flags, compiler/type error, FFI validation error, or I/O failure.
