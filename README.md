<p align="center">
  <img src="assets/phpurs-logo-badge.png" alt="phpurs logo" height="80" />
</p>

<h1 align="center">🐘<br>phpurs</h1>

<p align="center">
  Compile PureScript to <strong>typed PHP 8.4+</strong> and <strong>Composer-ready apps</strong>.
</p>

<p align="center">
  <strong>Faster than <code>purs</code> JS</strong> and <strong>1.7× faster than hand-written PHP</strong>, from a <strong>single binary</strong>.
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

Start a new project:

```bash
phpurs init hello && cd hello
phpurs --main Main && php output/Main/main.mod.php
```

Or in an existing [Spago](https://github.com/purescript/spago) project (after `spago fetch` populates `.spago/` and `spago.lock`, or using local `path:` overrides; note that libraries using JavaScript FFI such as `prelude`, `console`, or `arrays` need their `phpurs-*` PHP port in `workspace.extraPackages`; see the [Migration guide](docs/migration.md#from-a-purescript-javascript-project)):

```bash
phpurs --main Main && php output/Main/main.mod.php                   # Release build (default)
phpurs --dev --watch --main Main                                     # Fast incremental dev loop
phpurs --main Main --bundle-only && php output/Main/main.bundle.php  # Single-file bundle
```

Keep your existing PureScript IDE/LSP setup (see [Editor and LSP](#editor-and-lsp)).

<details>
<summary>Pin a version, download manually, or use Nix / npm / Composer</summary>

<!-- phpurs:install:start -->
Pin a specific version (`1.0.0`; `install.sh` verifies SHA-256 automatically):

```bash
# Installer script
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | PHPURS_VERSION=1.0.0 sh

# Optional npm package (JS host on Node.js 20+, for Spago/npm workspaces)
npm install --save-dev --save-exact --ignore-scripts phpurs@1.0.0

# Nix flake (see docs/nix.md)
nix run github:0x000000000000000000001/phpurs/v1.0.0 -- --version

# Wire Composer autoloader into generated entrypoints
phpurs --main Main --autoload-path vendor/autoload.php

# Source checkout
git clone https://github.com/0x000000000000000000001/phpurs.git && cd phpurs && git checkout v1.0.0
```

- **Manual binary:** download `phpurs-1.0.0-<target>` and its `-SHA256SUMS` from [release `v1.0.0`](https://github.com/0x000000000000000000001/phpurs/releases/tag/v1.0.0) (or [all releases](https://github.com/0x000000000000000000001/phpurs/releases)), verify, `chmod +x`, and place on `PATH` as `phpurs`.
<!-- phpurs:install:end -->

- **Composer dependencies:** `phpurs` merges discovered library requirements into `output/composer.json` (`phpurs/lib-deps`); reference `output` as a Composer path repository and pass `--autoload-path vendor/autoload.php`.
- **Adding PureScript libraries (`prelude`, `effect`, `console`, …):** see the [Quickstart](docs/quickstart.md).
- **Nix guide:** see [docs/nix.md](docs/nix.md) for development shells and `nix build`.

<!-- phpurs:source-version:start -->
For installation, start with the [latest published release](https://github.com/0x000000000000000000001/phpurs/releases/latest)
and the guides at its tag. This guide targets the version in this checkout:
`phpurs@1.0.0`.
<!-- phpurs:source-version:end -->

</details>

## Performance

Lower is better. Measured on Apple M4 Pro (macOS arm64, PHP 8.5.4 Zend JIT, Node 24 / V8). Full results in [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) · [Quality record](docs/quality.md).

> **No benchmark overfitting:** Every performance improvement driven by [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) is built as a general, semantics-preserving pass in `phpurs`, `purescript-backend-optimizer`, or `mu`, never a narrow pattern match tailored to a single test. Benchmarks serve as diagnostic probes to uncover structural compiler bottlenecks (boxing, closures, ownership, monadic overhead, data-structure dispatch) so gains carry over to real-world programs.

### Runtime

**Faster than `purs` JS. 1.7× faster than hand-written imperative PHP.**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-light.svg">
  <img alt="Runtime comparison: phpurs vs C, JavaScript, and PHP FFI (lower is better)" src="docs/assets/bench-runtime-light.svg">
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

<sub>Source table: [N benchmarks](https://github.com/0x000000000000000000001/altbak.pub#php)<br>Related table: [Extended (I/O, mutability, async)](https://github.com/0x000000000000000000001/altbak.pub#extended-results)</sub>

### Compilation

**5.3× faster cold builds in release and 8.1× faster with `--dev` (standalone Go native binary vs JS host), with byte-for-byte identical PHP output.**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-compile-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-compile-light.svg">
  <img alt="Cold end-to-end compilation: phpurs Go native (--dev and release) vs JS host (lower is better)" src="docs/assets/bench-compile-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-compile-ratio-js-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-compile-ratio-js-light.svg">
  <img alt="Cold end-to-end compilation ratio vs JS host: phpurs Go native (--dev and release) vs JS host (lower is better)" src="docs/assets/bench-compile-ratio-js-light.svg">
</picture>

<sub>Source table: [N projects cold (vs JS host)](https://github.com/0x000000000000000000001/altbak.pub#-to-php)</sub>

## Why phpurs?

PHP powers a huge share of web backends and existing production infrastructure, and teams running on PHP shouldn't have to give up PureScript's type system or pay a steep runtime penalty. `phpurs` compiles PureScript directly to fast, readable PHP 8.4+ without giving up iteration speed:

- **Faster than `purs` JS on PHP 8.5 JIT**: `0.76×` vs `purs` JS (`0.93×` geometric mean) and `1.70×` faster than hand-written imperative PHP across the Stable suite, with full `146 / 146` validated benchmark coverage.
- **Native PHP Fibers behind `Aff`**: `Effect.Aff` runs cooperatively on `Revolt\EventLoop`, working seamlessly with Amp v3 (`amphp/postgres`, `amphp/http-client`, `amphp/http-server`, `thesis/amqp`).
- **Fast dev & production workflow**: `--dev` skips heavy passes for fast iteration, `--watch` keeps an in-RAM module cache for millisecond rebuilds, `--bundle-only` emits a single deployable PHP file, and `output/composer.json` merges Composer requirements automatically.
- **Ergonomic, idiomatic PHP 8 FFI**: bind ordinary `declare(strict_types=1);` PHP functions, `Amp\Cancellation`, and associative arrays directly, with no `$exports` boilerplate, no manual currying, and no `Effect` thunks.
- **Zero Node.js, zero npm, zero `purs`**: ships as a single native binary embedding `mu`, `purescript-backend-optimizer`, and PHP codegen, with byte-for-byte parity against the JS host.
- **Production-ready (`v1.0.0`)**: 146/146 validated benchmarks + CI compile/runtime guardrails, 319 passing PureScript fixtures (Release + `--dev`, modular + bundle + JIT), 205 codegen & FFI tests across PHP 8.4/8.5, 11 sibling `phpurs-*` test suites, a runnable HTTP+SQLite API example, and a 2,711-module production app ([Quality record](docs/quality.md) · [Publication scope](docs/publication-scope.md)).

## Idiomatic PHP FFI

Implement a PureScript `foreign import` with ordinary PHP 8 functions in a `.php` file beside your `.purs` module, with `declare(strict_types=1);`, `namespace`, `use` imports, helper functions, and **zero `$exports` or async boilerplate**:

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

Your `.php` and `.js` files can live side by side next to the exact same `.purs` module, and your `.php` file remains standard PHP 8 you can lint (`php -l`), analyze with PHPStan/Psalm, and unit-test directly with PHPUnit or Pest. See the [PHP FFI guide](docs/ffi-idiomatic.md) and [Hello FFI](examples/hello-ffi/README.md).

## Guides

| I want to… | Read |
| --- | --- |
| Build my first app (zero-dep, libraries, Composer) | [Quickstart](docs/quickstart.md) · [phpurs-starter](https://github.com/0x000000000000000000001/phpurs-starter) |
| Migrate an existing JS PureScript project | [Migration guide](docs/migration.md#from-a-purescript-javascript-project) |
| Call PHP libraries from PureScript | [PHP FFI guide](docs/ffi-idiomatic.md) · [PHP runtime ABI](docs/ffi-contract.md) · [PHP libraries guide](docs/libraries.md) |
| Browse runnable examples | [Hello World](examples/hello-world/README.md) · [Hello FFI](examples/hello-ffi/README.md) · [Task list API](examples/task-list-api/README.md) ([all](examples/README.md)) |
| Deploy to production PHP | [Deployment models](docs/deployment.md) (Amp/Revolt workers, PHP-FPM, FrankenPHP, OPcache JIT) |
| Look up CLI flags (`init`, `--dev`, `--watch`, `-q`, `--bundle`, …) | [CLI reference](docs/cli.md) · [Nix guide](docs/nix.md) |
| Check limitations or diagnose an error | [Limitations](docs/limitations.md) · [Troubleshooting](docs/troubleshooting.md) |
| Inspect SemVer commitments, test coverage & benchmarks | [Publication scope](docs/publication-scope.md) · [Quality record](docs/quality.md) · [Benchmark protocol](docs/benchmark-protocol.md) · [Release procedure](docs/release.md) |
| Understand the compiler internals | [Architecture](docs/architecture.md) · [Compiler guide](docs/compiler.md) · [All docs](docs/index.md) |

## Editor and LSP

`phpurs` does not replace your editor's LSP. Keep using [`purescript-language-server`](https://github.com/nwolverson/purescript-language-server) (`purs ide`) or `purescript-analyzer` (`iris`) in VS Code, Cursor, Neovim, Emacs, Helix, or Zed.

- **PHP-only FFI projects (no `.js` files):** set `"purescript.codegenTargets": ["corefn"]` in your editor's LSP settings (for example `.vscode/settings.json`). This stops `purs ide` from requiring `.js` FFI modules; `phpurs` ignores upstream non-TAST `corefn.json` files automatically so both tools coexist cleanly in `output/` (or pass `--output <dir>` to isolate generated PHP and caches in a separate build directory).
- **Build loop while editing:** run `phpurs --dev --watch --main Main` in a terminal, or wire `phpurs` directly as your LSP build command (`phpurs` emits `purs`-compatible `--json-errors` diagnostics):

```json
{
  "purescript.codegenTargets": ["corefn"],
  "purescript.buildCommand": "phpurs --dev --json-errors --main Main"
}
```

## Development

```bash
git clone https://github.com/0x000000000000000000001/phpurs.git && cd phpurs
# git checkout <tag-or-commit>  # Optional: pin a specific version
./bin/setup && npm ci           # JS compiler host (bin/phpurs.js) + sibling pins
npm run build:native            # Autonomous native binary (via gopurs + Go)
npm run check                   # Format, conventions, docs, shell, goldens, 205 codegen tests
```

Contributions are very welcome (**AI-assisted contributions accepted**). See [development](docs/development.md), [contributing](CONTRIBUTING.md), [tools](tools/README.md), [libraries](docs/libraries.md), and [source manifest](bootstrap-sources.json).

## Credits and license

Built on [mu](https://github.com/0x000000000000000000001/mu) and [Arista's purescript-backend-optimizer](https://github.com/aristanetworks/purescript-backend-optimizer), inspired by [purescript-native](https://github.com/andyarvanitis/purescript-native) and [gopurs](https://github.com/0x000000000000000000001/gopurs).

[MIT license](LICENSE) · [NOTICE](NOTICE) · [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) · [SECURITY.md](SECURITY.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
