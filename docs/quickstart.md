# Quickstart

Compile and run PureScript on **PHP 8.4+** with zero Node.js and zero `purs`.

## Prerequisites

- **PHP 8.4+** (`php -v`; PHP 8.5 with Zend OPcache JIT gives the best runtime throughput)
- **Spago** (optional, requires Node.js; only needed in Step 3 when fetching external PureScript registry packages into `.spago/`. Zero Node.js and zero Spago are required for `phpurs` itself or `phpurs init`)
- **Composer** (optional, only needed when using external PHP SDKs such as Amp v3, `thesis/amqp`, or `aws/aws-sdk-php`; pure PureScript projects including `Aff` and `UUID` need zero Composer)

## 1. Install `phpurs`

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

Pure PureScript packages work unmodified. Packages that contain JavaScript FFI (`prelude`, `effect`, `console`, `arrays`, `strings`, `aff`, …) use their PHP ports from the `phpurs-*` repositories via `workspace.extraPackages` in `spago.yaml`:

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
      ref: master
    effect:
      git: https://github.com/0x000000000000000000001/phpurs-effect.git
      ref: master
    console:
      git: https://github.com/0x000000000000000000001/phpurs-console.git
      ref: master
```

Populate `.spago/` and `spago.lock` with `spago fetch` (or point `path:` overrides to local checkouts), then build:

*(Default branch names follow each upstream PureScript repository: older ports such as `prelude`, `effect`, and `console` use `master`, while newer ports such as `aff` use `main`. For reproducible builds, pin exact commit revisions from [`bootstrap-sources.json`](../bootstrap-sources.json).)*

```bash
phpurs --main Main && php output/Main/main.mod.php
```

See [PHP libraries guide](libraries.md) for the full port layout and [Migration guide](migration.md) when porting an existing JavaScript PureScript project.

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
