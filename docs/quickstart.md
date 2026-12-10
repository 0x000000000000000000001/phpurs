# Quickstart

Compile and run PureScript on **PHP 8.4+** with zero Node.js and zero `purs`.

## Prerequisites

- **PHP 8.4+** (`php -v`; PHP 8.5 with Zend OPcache JIT gives the best runtime throughput)
- **Spago** (optional, requires Node.js; only needed in Step 3 when fetching external PureScript registry packages into `.spago/`. Zero Node.js and zero Spago are required for `phpurs` itself or `phpurs init`)
- **Composer** (optional, only needed when using external PHP libraries or `Aff` with Revolt/Amp)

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

## 4. Wire Composer packages and `Aff` (Revolt Fibers)

When your project or `phpurs-*` libraries declare Composer packages (for example `revolt/event-loop`, `amphp/postgres`, `amphp/http-client`, `thesis/amqp`), `phpurs` merges every discovered `composer.json` into `output/composer.json` (`phpurs/lib-deps`).

Reference `output` as a Composer path repository in your root `composer.json`:

```json
{
  "require": {
    "phpurs/lib-deps": "@dev"
  },
  "repositories": [
    { "type": "path", "url": "output" }
  ]
}
```

Then install Composer dependencies and wire the autoloader:

```bash
phpurs --main Main --autoload-path vendor/autoload.php
composer install
php output/Main/main.mod.php
```

Generated entrypoints automatically require `vendor/autoload.php` and call `\Revolt\EventLoop::run()` after `main()` returns so asynchronous `Aff` fibers complete cleanly.

## Next steps

- [Writing Idiomatic PHP FFI](ffi-idiomatic.md): call PHP libraries and write async `EffectFnAff` functions with `Amp\Cancellation`
- [CLI reference](cli.md): all compiler flags and output modes
- [Examples](../examples/README.md): runnable `hello-world` and `hello-ffi` apps
