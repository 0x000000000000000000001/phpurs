<p align="center">
  <img src="assets/phpurs-logo-badge.png" alt="phpurs logo" height="80" />
</p>

<h1 align="center">🐘<br>phpurs</h1>

<p align="center">
  Compile PureScript to <strong>typed PHP 8.4+</strong> and <strong>Composer-ready apps</strong>.
</p>

<p align="center">
  <strong>Faster than <code>purs</code> JS</strong> (<code>0.77×</code> total) and <strong>1.68× faster than hand-written PHP</strong>, from a <strong>single binary</strong>.
</p>

<p align="center">
  <strong>Zero Node.js · Zero <a href="https://github.com/purescript/purescript"><code>purs</code></a> · Just PHP 8.4+</strong>
</p>

---

`phpurs` is an **autonomous native binary** embedding the [mu](https://github.com/0x000000000000000000001/mu) micro-compiler,
[`purescript-backend-optimizer`](https://github.com/aristanetworks/purescript-backend-optimizer), and typed PHP 8 codegen.
It emits clean **PHP 8.4+** modules (or a single self-contained bundle), merges Composer dependencies automatically, and runs `Aff` on native PHP Fibers with Revolt/Amp.
Targets **Linux amd64**, **Linux arm64**, and **macOS arm64**. Featured in [PHP Weekly](https://www.phpweekly.com/archive/2026-07-24.html).

## Quick start

Install `phpurs`:

```bash
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | sh
```

Start a new project (zero Node.js, zero Spago dependencies required):

```bash
phpurs init hello && cd hello
phpurs --main Main && php output/Main/main.mod.php
```

Or in an existing [Spago](https://github.com/purescript/spago) project (using `phpurs-*` ports in `workspace.extraPackages`; see [Migration guide](docs/migration.md)):

```bash
phpurs --main Main && php output/Main/main.mod.php                   # Modular PHP (default)
phpurs --main Main --bundle-only && php output/Main/main.bundle.php  # Single-file bundle
```

Keep your existing PureScript IDE/LSP setup (see [Editor and LSP](#editor-and-lsp)).

<details>
<summary>Pin a version, Composer integration, Nix, npm, or build from source</summary>

```bash
# Pin a specific version (install.sh verifies SHA-256 automatically)
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | PHPURS_VERSION=0.1.0 sh

# Optional npm package (Node.js host, for npm/Spago workspaces)
npm install --save-dev --save-exact phpurs@0.1.0

# Nix flake
nix run github:0x000000000000000000001/phpurs -- --version

# Wire Composer autoloader into generated entrypoints
phpurs --main Main --autoload-path vendor/autoload.php

# Build from source (native binary via gopurs + Go, or optional Node.js host)
git clone https://github.com/0x000000000000000000001/phpurs.git && cd phpurs
./bin/setup && npm ci && npm run build:native
```

- **Composer dependencies:** `phpurs` merges discovered library requirements into `output/composer.json` (`phpurs/lib-deps`); reference `output` as a Composer path repository and pass `--autoload-path vendor/autoload.php`.
- **Full setup & options:** see [Quickstart](docs/quickstart.md), [CLI reference](docs/cli.md), and [Development](docs/development.md).

</details>

## Performance

Lower is better. Measured on Apple M4 Pro (macOS arm64, PHP 8.5.4 Zend JIT, Node 24 / V8). Full results in [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) · [Quality record](docs/quality.md).

> **No benchmark overfitting:** Every performance improvement driven by [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) is built as a general, semantics-preserving pass in `phpurs`, `purescript-backend-optimizer`, or `mu`—never a narrow pattern match tailored to a single test. Benchmarks serve as diagnostic probes to uncover structural bottlenecks (closures, boxing, loop fusion, record allocation, string paths) so gains transfer to real applications.

### Runtime

**Faster than `purs` JS (`0.77×` total, `0.91×` geometric mean)** and **1.68× faster than hand-written imperative PHP** across all 106 benchmarks *(106/106 Stable, 0 WIP)*.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-light.svg">
  <img alt="Runtime comparison (106 benchmarks): phpurs vs C, JavaScript, and PHP FFI (lower is better)" src="docs/assets/bench-runtime-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-ratio-c-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-ratio-c-light.svg">
  <img alt="Runtime comparison ratio vs C (-O3): phpurs vs C, JavaScript, and PHP FFI (lower is better)" src="docs/assets/bench-runtime-ratio-c-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-ratio-js-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-ratio-js-light.svg">
  <img alt="Runtime comparison ratio vs purs JS: phpurs vs C, JavaScript, and PHP FFI (lower is better)" src="docs/assets/bench-runtime-ratio-js-light.svg">
</picture>

<sub>Source table: [PHP core benchmarks (106/106 Stable)](https://github.com/0x000000000000000000001/altbak.pub#php) · [Quality record](docs/quality.md) · [Optimization audit](audit/2026-09-08/r10-integrated/report.md)</sub>

## Why phpurs?

- **Beats `purs` JS on PHP 8.5 JIT**: `192.99 ms` vs `250.63 ms` (`0.77×` total, `0.91×` geometric mean) and `1.68×` faster than hand-written imperative PHP (`324.45 ms`) across 106 benchmarks.
- **Native PHP Fibers behind `Aff`**: `Effect.Aff` runs cooperatively on `Revolt\EventLoop`, working seamlessly with Amp v3 (`amphp/postgres`, `amphp/http-client`, `amphp/http-server`, `thesis/amqp`).
- **Idiomatic PHP 8 FFI**: write normal `declare(strict_types=1);` PHP functions beside your `.purs` modules—no `$exports`, no manual currying, no `Effect` thunks, automatic `Amp\Cancellation` injection, and recursive `array → Record` adaptation.
- **Automatic Composer integration**: collects PHP dependencies across libraries into `output/composer.json`, and emits either modular PHP files or a single self-contained `main.bundle.php`.
- **Zero Node.js, zero `purs`**: ships as a single native binary embedding `mu`, `purescript-backend-optimizer`, and PHP codegen.
- **Thoroughly tested (`v0.1.0`)**: 106/106 Stable benchmarks, 192+ codegen & FFI tests, 13 golden PHP snapshots, 56 `phpurs-*` library ports, and validated on a 2,711-module production application ([Quality record](docs/quality.md)).

## Idiomatic PHP FFI

Implement a PureScript `foreign import` with ordinary PHP 8 functions in a `.php` file beside your `.purs` module—with `declare(strict_types=1);`, `namespace`, `use` imports, helper functions, and **zero `$exports` or async boilerplate**:

```purescript
-- src/Greet.purs
foreign import greet :: String -> String
foreign import logLine :: String -> Effect Unit
foreign import fetchBodyImpl :: String -> EffectFnAff { body :: String, status :: Int }

fetchBody :: String -> Aff { body :: String, status :: Int }
fetchBody url = fromEffectFnAff (fetchBodyImpl url)
```

```php
<?php
// src/Greet.php
declare(strict_types=1);

use Amp\Cancellation;
use Amp\Http\Client\HttpClientBuilder;
use Amp\Http\Client\Request;

function greet(string $name): string { return "Hello from {$name}"; }
function logLine(string $msg): void { echo $msg . PHP_EOL; } // auto-wrapped as lazy Effect

function fetchBodyImpl(Cancellation $cancel, string $url): array {
    // Runs on a Revolt Fiber; \Throwable rejects Aff; Cancellation wires into Aff cancel;
    // associative arrays adapt to PureScript records automatically.
    $response = HttpClientBuilder::buildDefault()->request(new Request($url), $cancel);
    return ['body' => $response->getBody()->buffer($cancel), 'status' => $response->getStatus()];
}
```

See [Writing Idiomatic PHP FFI](docs/ffi-idiomatic.md) for `#[\PhpursExport]`, `\PhpursCancelToken`, typed callbacks, and `\phpurs_aff*` / `\phpurs_just*` helpers (legacy `$exports[...]` fragments remain 100% supported).

## Guides

| I want to… | Read |
| --- | --- |
| Get started from scratch (`install.sh`, `phpurs init`, Composer) | [Quickstart](docs/quickstart.md) · [Examples](examples/README.md) · [phpurs-starter](https://github.com/0x000000000000000000001/phpurs-starter) |
| Call PHP libraries & write FFI (idiomatic PHP 8, `EffectFnAff`, Fibers) | [Writing Idiomatic PHP FFI](docs/ffi-idiomatic.md) · [PHP runtime ABI](docs/ffi-contract.md) · [PHP libraries guide](docs/libraries.md) |
| Look up CLI commands & flags (`init`, `--bundle`, `--autoload-path`, …) | [CLI reference](docs/cli.md) |
| Migrate an existing PureScript JS app or legacy `$exports` FFI | [Migration guide](docs/migration.md) |
| Check PHP runtime notes, limits, or fix an error | [Limitations](docs/limitations.md) · [Troubleshooting](docs/troubleshooting.md) |
| Inspect test coverage & `106/106 Stable` benchmarks | [Quality record](docs/quality.md) |
| Understand caching, build profiling & `.purmeta` | [Module cache](docs/cache.md) · [Build profile](docs/build-profile.md) · [Purmeta profile](docs/purmeta-profile.md) |
| Understand the compiler internals & contribute | [Architecture](docs/architecture.md) · [Compiler guide](docs/compiler.md) · [Contributing](CONTRIBUTING.md) · [All docs](docs/index.md) |

## Editor and LSP

`phpurs` does not replace your editor's LSP. Keep using [`purescript-language-server`](https://github.com/nwolverson/purescript-language-server) (`purs ide`) or `purescript-analyzer` (`iris`) in VS Code, Cursor, Neovim, Emacs, Helix, or Zed.

## License

MIT — see [LICENSE](LICENSE), [NOTICE](NOTICE), and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
Security reports: [SECURITY.md](SECURITY.md) · Community standards: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
