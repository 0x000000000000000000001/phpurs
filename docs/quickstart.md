# Quickstart

Compile and run PureScript on **PHP 8.4+** with zero Node.js and zero `purs`.

## Prerequisites

- **PHP 8.4+** (`php -v`; PHP 8.5 with Zend OPcache JIT gives the best runtime throughput)
- **Spago** (optional, requires Node.js; only needed in Step 3 when fetching external PureScript registry packages into `.spago/`. Zero Node.js and zero Spago are required for `phpurs` itself or `phpurs init`)
- **Composer** (optional, only needed when using external PHP SDKs such as Amp v3, `thesis/amqp`, or `aws/aws-sdk-php`; pure PureScript projects including `Aff` and `UUID` need zero Composer)

## 1. Install `phpurs`

Install (or update) the standalone native binary:

```bash
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | sh
phpurs --version
```

Supported prebuilt targets: **macOS arm64**, **Linux amd64**, and **Linux arm64**.
See [README](../README.md) for Nix, npm, and source builds.

## 2. Create and run a project

```bash
phpurs init hello && cd hello
phpurs --main Main && php output/Main/main.mod.php
```

Expected output:

```text
Hello from phpurs!
fib(35) = 9227465
```

Emit a single self-contained PHP file instead of modular files:

```bash
phpurs --main Main --bundle-only && php output/Main/main.bundle.php
```

`phpurs init` generates a zero-dependency project:

- `spago.yaml`: package configuration
- `src/Main.purs`: PureScript ADT + tail-recursive `fib` + foreign imports
- `src/Main.php`: ordinary PHP 8 functions (no `$exports` boilerplate)
- `.gitignore`: ignores `output/` and `vendor/`

## 3. Add PureScript libraries (`phpurs-*` ports)

Pure PureScript packages (with no JavaScript FFI) work unmodified from the PureScript Registry. Packages that contain JavaScript FFI (`prelude`, `effect`, `console`, `arrays`, `strings`, `aff`, ...) use their PHP ports from the `phpurs-*` repositories via `workspace.extraPackages` in `spago.yaml` (see the [Libraries guide](libraries.md) for all pinned ports and a copy-pasteable `extraPackages` snippet).

### Option A: Spago workspace (recommended)

Declare the pinned `phpurs-*` overrides under `workspace.extraPackages` in `spago.yaml`:

<!-- phpurs:libraries-spago:start -->
```yaml
package:
  name: my-app
  dependencies:
    - prelude
    - effect
    - console

workspace:
  packageSet:
    registry: 77.10.1
  extraPackages:
    prelude:
      git: https://github.com/0x000000000000000000001/phpurs-prelude.git
      ref: 7082e989ffc76af604cbd5946a9a11546daab17d
    effect:
      git: https://github.com/0x000000000000000000001/phpurs-effect.git
      ref: b6352d88fdf68ed8dc6cb8d19036345ab5287fa7
    console:
      git: https://github.com/0x000000000000000000001/phpurs-console.git
      ref: 2fc9cd80aff7a6bde995db050fff7b4436143a62
```
<!-- phpurs:libraries-spago:end -->

Populate `.spago/` and `spago.lock` once with `spago fetch` (you do **not** need `spago build` or an external `purs`), then compile and run:

```bash
spago fetch
phpurs --main Main && php output/Main/main.mod.php
```

*(If you prefer tracking repository heads instead of pinned commits, default branch names follow each upstream PureScript repository: older ports such as `prelude`, `effect`, and `console` use `master`, while newer ports such as `aff` use `main`.)*

### Option B: Local `path:` checkouts (zero Node.js, zero Spago)

Clone the pinned ports next to your project directory:

<!-- phpurs:libraries-clone:start -->
```bash
cd ..
git clone https://github.com/0x000000000000000000001/phpurs-prelude.git
git -C phpurs-prelude checkout --detach 7082e989ffc76af604cbd5946a9a11546daab17d
git clone https://github.com/0x000000000000000000001/phpurs-effect.git
git -C phpurs-effect checkout --detach b6352d88fdf68ed8dc6cb8d19036345ab5287fa7
git clone https://github.com/0x000000000000000000001/phpurs-console.git
git -C phpurs-console checkout --detach 2fc9cd80aff7a6bde995db050fff7b4436143a62
cd hello
```
<!-- phpurs:libraries-clone:end -->

Point `workspace.extraPackages` at the local directories in `hello/spago.yaml`:

```yaml
package:
  name: hello
  dependencies:
    - prelude
    - effect
    - console

workspace:
  extraPackages:
    prelude:
      path: ../phpurs-prelude
    effect:
      path: ../phpurs-effect
    console:
      path: ../phpurs-console
```

Remove `src/Main.php`, replace `src/Main.purs` with a `Prelude` + `Effect.Console.log` `main`, and compile directly without Spago:

```bash
rm -f src/Main.php
phpurs --main Main && php output/Main/main.mod.php
```

> **Note on transitive dependencies without `spago.lock`:** `prelude`, `effect`, and `console` have no external PureScript dependencies, so cloning just those three works standalone. If you add a port that depends on pure PureScript packages (such as `maybe`, `either`, or `tuples`) without a `spago.lock`, you must also clone and list those pure dependencies under `workspace.extraPackages.*.path`. For larger dependency graphs, use Option A (`spago fetch`) so Spago resolves pure Registry packages automatically.

See the [Libraries guide](libraries.md) for the full port catalog and [Migration guide](migration.md) when porting an existing JavaScript PureScript project.

## 4. Use Composer packages and `Aff` (PHP Fibers / Revolt)

Pure PureScript projects (including `Effect.Aff` and `Data.UUID`) require **zero Composer**: `phpurs-aff` includes a built-in pure-PHP Fiber micro-scheduler (`\PhpursEventLoop`) that generated entrypoints drain automatically after `main()` returns.

When your application calls external PHP SDKs (for example `amphp/postgres`, `amphp/http-client`, `amphp/http-server`, `thesis/amqp`, or `aws/aws-sdk-php`), install them directly in a standard root `composer.json`:

```bash
composer require amphp/http-client
phpurs --main Main
php output/Main/main.mod.php
```

No `output/composer.json` or path repository is needed:

- Generated entrypoints automatically resolve the relative path to `vendor/autoload.php` from your `--output` directory when present (pass `--autoload-path <path>` to point to a custom autoloader and fail fast if it is missing).
- Whenever `revolt/event-loop` is loaded through Composer (for instance via any Amp v3 package), `phpurs-aff` automatically delegates to `\Revolt\EventLoop` so `Aff` and Amp v3 share one event loop.
- `phpurs` checks your `composer.json`, `vendor/composer/installed.json`, and `.php` FFI namespace references at compile time and reports actionable warnings if `composer install` or a required package is missing.

## Next steps

- [Writing Idiomatic PHP FFI](ffi-idiomatic.md): call PHP libraries and write async `EffectFnAff` functions with `Amp\Cancellation`
- [CLI reference](cli.md): all compiler flags and output modes
- [Examples](../examples/README.md): runnable `hello-world`, `hello-ffi`, `composer-ffi`, and `task-list-api` apps
