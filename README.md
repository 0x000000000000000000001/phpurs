<p align="center">
  <img src="assets/phpurs-logo-badge.png" alt="phpurs logo" height="80" />
</p>

<h1 align="center">🐘<br>phpurs</h1>

<p align="center">
  Compile PureScript to <strong>typed PHP 8.4+</strong> and <strong>Composer-ready apps</strong>.
</p>

<p align="center">
  <strong>Faster than <code>purs</code> JS</strong> (<code>0.76×</code> total) and <strong>1.70× faster than hand-written PHP</strong>, from a <strong>single binary</strong>.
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

Or in an existing [Spago](https://github.com/purescript/spago) project (after `spago fetch` populates `.spago/` and `spago.lock`, or using local `path:` overrides; libraries with JS FFI such as `prelude`, `effect`, or `console` use their `phpurs-*` port in `workspace.extraPackages`—see the [Migration guide](docs/migration.md)):

```bash
phpurs --main Main && php output/Main/main.mod.php                   # Modular PHP (Release default)
phpurs --main Main --dev --watch                                     # Fast --dev watch mode
phpurs --main Main --bundle-only && php output/Main/main.bundle.php  # Single-file bundle
```

Keep your existing PureScript IDE/LSP setup (see [Editor and LSP](#editor-and-lsp)).

<details>
<summary>Pin a version, Composer integration, Nix, npm, or build from source</summary>

```bash
# Pin a specific version (install.sh verifies SHA-256 automatically)
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | PHPURS_VERSION=1.0.0 sh

# Optional npm package (JS host on Node.js, for npm/Spago workspaces)
npm install --save-dev --save-exact --ignore-scripts phpurs@1.0.0

# Nix flake (see docs/nix.md)
nix run github:0x000000000000000000001/phpurs -- --version

# Wire Composer autoloader into generated entrypoints
phpurs --main Main --autoload-path vendor/autoload.php

# Source checkout
git clone https://github.com/0x000000000000000000001/phpurs.git && cd phpurs && git checkout v1.0.0
```

- **Manual binary:** download `phpurs-1.0.0-<target>` and `SHA256SUMS` from [release `v1.0.0`](https://github.com/0x000000000000000000001/phpurs/releases/tag/v1.0.0) (or [all releases](https://github.com/0x000000000000000000001/phpurs/releases)), verify, `chmod +x`, and place on `PATH` as `phpurs`.
- **Composer dependencies:** `phpurs` merges discovered library requirements into `output/composer.json` (`phpurs/lib-deps`); reference `output` as a Composer path repository and pass `--autoload-path vendor/autoload.php`.
- **Adding PureScript libraries (`prelude`, `effect`, `console`, …):** see [Quickstart](docs/quickstart.md).
- **Nix guide:** see [docs/nix.md](docs/nix.md) for development shells and `nix build`.

</details>

## Performance

Lower is better. Measured on Apple M4 Pro (macOS arm64, PHP 8.5.4 Zend JIT, Node 24 / V8). Full results in [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) · [Quality record](docs/quality.md).

> **No benchmark overfitting:** Every performance improvement driven by [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) is built as a general, semantics-preserving pass in `phpurs`, `purescript-backend-optimizer`, or `mu`—never a narrow pattern match tailored to a single test. Benchmarks serve as diagnostic probes to uncover structural bottlenecks (closures, boxing, loop fusion, record allocation, string paths) so gains transfer to real applications.

### Runtime

**Faster than `purs` JS (`0.76×` total, `0.93×` geometric mean)** and **1.70× faster than hand-written imperative PHP** across all **106 Stable** core & library benchmarks (`191.18 ms` vs `250.63 ms` JS / `324.45 ms` PHP FFI), with **146 / 146** total suite coverage (`417.85 ms`, `1.30×` /JS including all 40 newly added WIP macro benchmarks).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-light.svg">
  <img alt="Runtime comparison (106 stable benchmarks): phpurs vs C, JavaScript, and PHP FFI (lower is better)" src="docs/assets/bench-runtime-light.svg">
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

<sub>Source table: [PHP core benchmarks (146/146: 106 Stable + 40 WIP)](https://github.com/0x000000000000000000001/altbak.pub#php) · [Benchmark protocol](docs/benchmark-protocol.md) · [Quality record](docs/quality.md) · [Optimization audit](audit/2026-09-08/r10-integrated/report.md)</sub>

### Cold compilation

**5.3× faster cold compile** with the standalone Go native binary (`0.19×` median /JS in Release, `0.15×` median /JS with `--dev`, **`9.74 s`** Release / **`6.35 s`** `--dev` vs `51.23 s` JS across 21 projects, with 100% byte-exact JS == Native output identity across all 2,283 emitted files).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-compile-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-compile-light.svg">
  <img alt="Cold end-to-end compilation time across 21 projects: phpurs native --dev vs native Release vs JS host (lower is better)" src="docs/assets/bench-compile-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-compile-ratio-js-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-compile-ratio-js-light.svg">
  <img alt="Cold end-to-end compilation median ratio vs JS host across 21 projects (lower is better)" src="docs/assets/bench-compile-ratio-js-light.svg">
</picture>

<sub>Source table: [PHP cold compilation benchmarks (21 projects)](https://github.com/0x000000000000000000001/altbak.pub#-to-php)</sub>

## Why phpurs?

- **Beats `purs` JS on PHP 8.5 JIT**: `191.18 ms` vs `250.63 ms` (`0.76×` total, `0.93×` geometric mean) and `1.70×` faster than hand-written imperative PHP (`324.45 ms`) across 106 Stable benchmarks, with full **146 / 146** validated coverage.
- **Native PHP Fibers behind `Aff`**: `Effect.Aff` runs cooperatively on `Revolt\EventLoop`, working seamlessly with Amp v3 (`amphp/postgres`, `amphp/http-client`, `amphp/http-server`, `thesis/amqp`).
- **Idiomatic PHP 8 FFI**: write normal `declare(strict_types=1);` PHP functions beside your `.purs` modules—no `$exports`, no manual currying, no `Effect` thunks, automatic `Amp\Cancellation` injection, and recursive `array → Record` adaptation.
- **Fast dev & production workflow**: `--dev` skips heavy passes for fast iteration, `--watch` keeps an in-RAM module cache for millisecond rebuilds, `--bundle-only` emits a single deployable PHP file, and `output/composer.json` merges Composer requirements automatically.
- **Zero Node.js, zero `purs`**: ships as a single native binary embedding `mu`, `purescript-backend-optimizer`, and PHP codegen, with byte-for-byte parity against the JS host.
- **Production-ready (`v1.0.0`)**: 146/146 validated benchmarks + CI compile/runtime guardrails, 319 passing PureScript fixtures (Release + `--dev`, modular + bundle + JIT), 195 codegen & FFI tests across PHP 8.4/8.5, 11 sibling `phpurs-*` test suites, a runnable HTTP+SQLite API example, and a 2,711-module production app ([Quality record](docs/quality.md) · [Publication scope](docs/publication-scope.md)).

## Idiomatic PHP FFI

Implement a PureScript `foreign import` with ordinary PHP 8 functions in a `.php` file beside your `.purs` module—with `declare(strict_types=1);`, `namespace`, `use` imports, helper functions, and **zero `$exports` or async boilerplate**:

```purescript
-- src/Greet.purs
import Effect (Effect)
import Effect.Aff (Aff)
import Effect.Aff.Compat (EffectFnAff, fromEffectFnAff)

foreign import greet :: String -> String
foreign import firstOr :: forall a. a -> Array a -> a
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

function firstOr(mixed $fallback, array $xs): mixed {
    return $xs === [] ? $fallback : $xs[0];
}

function logLine(string $msg): void { echo $msg . PHP_EOL; } // auto-wrapped as a lazy Effect

function fetchBodyImpl(Cancellation $cancel, string $url): array {
    // Runs on a Revolt Fiber; \Throwable rejects Aff; $cancel wires into Aff cancellation;
    // associative arrays adapt recursively to PureScript records automatically.
    $response = HttpClientBuilder::buildDefault()->request(new Request($url), $cancel);
    return ['body' => $response->getBody()->buffer($cancel), 'status' => $response->getStatus()];
}
```

Compare with the JavaScript FFI equivalent for the **exact same `src/Greet.purs`**:

```js
// src/Greet.js
export const greet = name => "Hello from " + name;

export const firstOr = fallback => xs => xs.length === 0 ? fallback : xs[0];

export const logLine = msg => () => { console.log(msg); };

export const fetchBodyImpl = url => (onError, onSuccess) => {
    const ac = new AbortController();
    fetch(url, { signal: ac.signal })
        .then(async res => ({ body: await res.text(), status: res.status }))
        .then(onSuccess, onError);
    return (_err, _onCancelErr, onCancelOk) => { ac.abort(); onCancelOk(); };
};
```

**How `phpurs` bridges the types automatically:**

- **Pure functions** stay unboxed and direct, with no manual currying closures.
- **`Effect`** runs lazily with no `static fn () => ...` thunk boilerplate.
- **`EffectFnAff`** (lifted into `Aff` via `fromEffectFnAff`) runs on a **Revolt Fiber**, maps `\Throwable` to `Aff` errors, adapts associative arrays to PureScript records recursively, and wires an optional leading **`Amp\Cancellation`** (or `\PhpursCancelToken`) directly into `Aff` cancellation.
- **Reserved PHP keywords** can be exported cleanly with `#[\PhpursExport('...')]`, and legacy `$exports[...]` fragments remain 100% supported.

**Built for multi-backend PureScript.** Because `Effect` and `EffectFnAff` are standard PureScript contracts, each backend maps them to its own native async and cancellation model: `() =>` thunks, callbacks, and a manual `AbortController` canceler in JS, versus Revolt Fibers and `Amp\Cancellation` in PHP.

Your `.php` and `.js` files can live side by side next to the exact same `.purs` module, and your `.php` file remains standard PHP 8 you can lint (`php -l`), analyze with PHPStan/Psalm, and unit-test directly with PHPUnit or Pest. See [Writing Idiomatic PHP FFI](docs/ffi-idiomatic.md) and [Hello FFI](examples/hello-ffi/README.md).

## Guides

| I want to… | Read |
| --- | --- |
| Build my first app (zero-dep, libraries, Composer) | [Quickstart](docs/quickstart.md) · [phpurs-starter](https://github.com/0x000000000000000000001/phpurs-starter) |
| Migrate an existing JS PureScript app or legacy `$exports` FFI | [Migration guide](docs/migration.md) |
| Call PHP libraries & write FFI (idiomatic PHP 8, `EffectFnAff`, Fibers) | [Writing Idiomatic PHP FFI](docs/ffi-idiomatic.md) · [PHP runtime ABI](docs/ffi-contract.md) · [PHP libraries guide](docs/libraries.md) |
| Browse runnable examples | [Hello World](examples/hello-world/README.md) · [Hello FFI](examples/hello-ffi/README.md) · [Task List HTTP + SQLite API](examples/task-list-api/README.md) ([all](examples/README.md)) |
| Deploy to production PHP | [Deployment models](docs/deployment.md) (Amp/Revolt workers, PHP-FPM, FrankenPHP, OPcache JIT) |
| Look up CLI commands & flags (`init`, `--dev`, `--watch`, `-q`, `--bundle`, …) | [CLI reference](docs/cli.md) · [Nix guide](docs/nix.md) |
| Check PHP runtime notes, limits, or diagnose an error | [Limitations](docs/limitations.md) · [Troubleshooting](docs/troubleshooting.md) |
| Inspect SemVer commitments, test coverage & benchmark protocol | [Publication scope](docs/publication-scope.md) · [Quality record](docs/quality.md) · [Benchmark protocol](docs/benchmark-protocol.md) · [Release procedure](docs/release.md) |
| Understand the compiler internals & contribute | [Architecture](docs/architecture.md) · [Compiler guide](docs/compiler.md) · [All docs](docs/index.md) |

## Editor and LSP

`phpurs` does not replace your editor's LSP. Keep using [`purescript-language-server`](https://github.com/nwolverson/purescript-language-server) (`purs ide`) or `purescript-analyzer` (`iris`) in VS Code, Cursor, Neovim, Emacs, Helix, or Zed.

- **PHP-only FFI projects (no `.js` files):** set `"purescript.codegenTargets": ["corefn"]` in your editor's LSP settings (for example `.vscode/settings.json`). This stops `purs ide` from requiring `.js` FFI modules; `phpurs` ignores upstream non-TAST `corefn.json` files automatically so both tools coexist cleanly in `output/` (or pass `--output <dir>` to isolate generated PHP and caches).
- **LSP build diagnostics:** wire `phpurs` directly as your LSP build command (`phpurs` emits `purs`-compatible `--json-errors` diagnostics):

```json
{
  "purescript.codegenTargets": ["corefn"],
  "purescript.buildCommand": "phpurs --json-errors --main Main"
}
```

## Development

```bash
git clone https://github.com/0x000000000000000000001/phpurs.git && cd phpurs
./bin/setup && npm ci          # JS compiler host (bin/phpurs.js) + sibling pins
npm run build:native           # Autonomous native binary (via gopurs + Go)
npm run check                  # Format, conventions, docs, shell, goldens, 195 codegen tests
```

Contributions are very welcome (**AI-assisted contributions accepted**). See [development](docs/development.md), [contributing](CONTRIBUTING.md), [Nix guide](docs/nix.md), and [libraries](docs/libraries.md).

## Credits and license

Built on [mu](https://github.com/0x000000000000000000001/mu) and [Arista's purescript-backend-optimizer](https://github.com/aristanetworks/purescript-backend-optimizer), inspired by [purescript-native](https://github.com/andyarvanitis/purescript-native) and [gopurs](https://github.com/0x000000000000000000001/gopurs).

[MIT license](LICENSE) · [NOTICE](NOTICE) · [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) · [SECURITY.md](SECURITY.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
