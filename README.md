<p align="center">
  <img src="assets/phpurs-logo-badge.png" alt="phpurs logo" height="80" />
</p>

<h1 align="center">🐘<br>phpurs</h1>

<p align="center">
  Compile PureScript to <strong>typed PHP 8.4+</strong> and <strong>Composer-ready apps</strong>.
</p>

<p align="center">
  <strong>Faster than <code>purs</code> JS</strong> and <strong>hand-written PHP</strong>, from a <strong>single binary</strong>.
</p>

<p align="center">
  <strong>Zero Node.js · Zero <a href="https://github.com/purescript/purescript"><code>purs</code></a> · Just PHP 8.4+</strong>
</p>

---

`phpurs` is an **autonomous native binary** embedding the [mu](https://github.com/0x000000000000000000001/mu) micro-compiler,
[`purescript-backend-optimizer`](https://github.com/aristanetworks/purescript-backend-optimizer), and typed PHP 8 codegen.
It emits clean **PHP 8.4+** modules (or a single self-contained bundle), works with zero Composer for pure PureScript apps (including `Aff` and `UUID`), and integrates directly with Composer SDKs and Amp v3 / Revolt Fibers.
Targets **Linux amd64**, **Linux arm64**, and **macOS arm64**.

![phpurs single-binary pipeline: PureScript source through phpurs into typed PHP 8.4+ modules or bundle, with zero Node.js and zero purs](docs/assets/phpurs-funnel.png)

## Try it and delete it (no global install)

Install in a temporary folder without touching `~/.local/bin` or your `PATH`:

```bash
mkdir -p /tmp/phpurs-try && cd /tmp/phpurs-try
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | PHPURS_INSTALL_DIR="$PWD" sh
./phpurs init hello && cd hello
```

Compile:

```bash
../phpurs --main Main
```

Run:

```bash
php output/Main/main.mod.php
```

Clean up everything afterwards:

```bash
cd ~ && rm -rf /tmp/phpurs-try
```

## Quick start

Install `phpurs` globally:

```bash
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | sh
```

Start a new project:

```bash
phpurs init hello && cd hello
phpurs --main Main && php output/Main/main.mod.php
```

Or in an existing [Spago](https://github.com/purescript/spago) project:

```bash
spago fetch                                                          # Once, to populate .spago/ and spago.lock
phpurs --main Main && php output/Main/main.mod.php                   # Release build (default)
phpurs --dev --watch --main Main                                     # Fast incremental dev loop
phpurs --main Main --bundle-only && php output/Main/main.bundle.php  # Single-file bundle
```

Keep your existing PureScript IDE/LSP setup (see [Editor and LSP](#editor-and-lsp)).

<details>
<summary>Pin a version, download manually, or use Nix / npm / Composer</summary>

<!-- phpurs:install:start -->
Pin a specific version (`1.4.0`; `install.sh` verifies SHA-256 automatically):

```bash
# Installer script
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | PHPURS_VERSION=1.4.0 sh

# Optional npm package (JS host on Node.js 20+, for Spago/npm workspaces)
npm install --save-dev --save-exact --ignore-scripts phpurs@1.4.0

# Nix flake (see docs/nix.md)
nix run github:0x000000000000000000001/phpurs/v1.4.0 -- --version

# Optional: override the auto-detected vendor/autoload.php path
phpurs --main Main --autoload-path vendor/autoload.php

# Source checkout
git clone https://github.com/0x000000000000000000001/phpurs.git && cd phpurs && git checkout v1.4.0
```

- **Manual binary:** download `phpurs-1.4.0-<target>` and its `-SHA256SUMS` from [release `v1.4.0`](https://github.com/0x000000000000000000001/phpurs/releases/tag/v1.4.0) (or [all releases](https://github.com/0x000000000000000000001/phpurs/releases)), verify, `chmod +x`, and place on `PATH` as `phpurs`.
<!-- phpurs:install:end -->

- **Composer dependencies:** pure PureScript apps (including `Aff` and `UUID`) require zero Composer. When using PHP SDKs, manage them in a single standard root `composer.json` (`composer require ...`); generated entrypoints automatically require `vendor/autoload.php` when present, and compile-time/runtime diagnostics flag missing packages.
- **Adding PureScript libraries (`prelude`, `effect`, `console`, `aff`, ...):** see the [Libraries guide](docs/libraries.md) and [Quickstart](docs/quickstart.md#3-add-purescript-libraries-phpurs--ports).
- **Nix guide:** see [docs/nix.md](docs/nix.md) for development shells and `nix build`.

<!-- phpurs:source-version:start -->
For installation, start with the [latest published release](https://github.com/0x000000000000000000001/phpurs/releases/latest)
and the guides at its tag. This guide targets the version in this checkout:
`phpurs@1.4.0`.
<!-- phpurs:source-version:end -->

</details>

## Performance

Lower is better. Measured on Apple M4 Pro (macOS arm64, PHP 8.5.4 Zend JIT, Node 24 / V8). Full results in [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) · [Quality record](docs/quality.md).

### Runtime

**Faster** than `purs` JS and hand-written imperative PHP.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-dark.svg?v=f41b5ec6">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-light.svg?v=7f546a3c">
  <img alt="Runtime comparison: phpurs vs PHP FFI (imp.) and purs JS (lower is better)" src="docs/assets/bench-runtime-light.svg?v=7f546a3c">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-ratio-js-dark.svg?v=35528368">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-ratio-js-light.svg?v=6b84849f">
  <img alt="Runtime comparison ratio vs purs JS: phpurs vs PHP FFI (imp.) and purs JS (lower is better)" src="docs/assets/bench-runtime-ratio-js-light.svg?v=6b84849f">
</picture>

<sub>Source table: [151 benchmarks](https://github.com/0x000000000000000000001/altbak.pub#php)<br>Related table: [Extended (I/O, mutability, async)](https://github.com/0x000000000000000000001/altbak.pub#extended-results)</sub>

### Compilation

**Faster** than [Iris](https://github.com/purefunctor/purescript-iris) and `purs → JS` in both `--dev` and release (cold + incremental rebuilds on [`b8x`](https://github.com/0x000000000000000000001/b8x.pub)).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-b8x-dark.svg?v=d3dcfb16">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-b8x-light.svg?v=dc4d68a7">
  <img alt="End-to-end b8x compilation: PS to IR (mu), PHP (phpurs), and JS (iris, purs) (lower is better)" src="docs/assets/bench-b8x-light.svg?v=dc4d68a7">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-b8x-ratio-js-dark.svg?v=85505034">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-b8x-ratio-js-light.svg?v=073a5cfd">
  <img alt="End-to-end b8x compilation ratio vs purs JS: PS to IR (mu), PHP (phpurs), and JS (iris, purs) (lower is better)" src="docs/assets/bench-b8x-ratio-js-light.svg?v=073a5cfd">
</picture>

**Incremental rebuilds** (single-file edits): **far faster** than both [Iris](https://github.com/purefunctor/purescript-iris) and `purs → JS` across all three scenarios.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-b8x-inc-literal-dark.svg?v=39c7b9cd">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-b8x-inc-literal-light.svg?v=b92ace92">
  <img alt="Incremental b8x compilation (entry literal edit in Test.Main across 2,711 modules): PS to IR (mu), PHP (phpurs), and JS (iris, purs) (lower is better)" src="docs/assets/bench-b8x-inc-literal-light.svg?v=b92ace92">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-b8x-inc-structural-dark.svg?v=0e81e9b6">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-b8x-inc-structural-light.svg?v=97cb964e">
  <img alt="Incremental b8x compilation (entry structural export edit in Test.Main across 2,711 modules): PS to IR (mu), PHP (phpurs), and JS (iris, purs) (lower is better)" src="docs/assets/bench-b8x-inc-structural-light.svg?v=97cb964e">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-b8x-inc-shared-dark.svg?v=0ca4c102">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-b8x-inc-shared-light.svg?v=471b98da">
  <img alt="Incremental b8x compilation (shared utility edit in Util.Json.String across 2,711 modules): PS to IR (mu), PHP (phpurs), and JS (iris, purs) (lower is better)" src="docs/assets/bench-b8x-inc-shared-light.svg?v=471b98da">
</picture>

<sub>Source table: [`b8x` JS vs Go vs PHP vs Rust](https://github.com/0x000000000000000000001/altbak.pub#focus-on-b8x-js-vs-go-vs-php-vs-rust-end-to-end-compilation-2711-modules-testmain)<br>Related table: [N projects cold (vs JS host)](https://github.com/0x000000000000000000001/altbak.pub#-to-php)</sub>

## Using PureScript libraries (`phpurs-*`)

- **Pure PureScript libraries** (no JavaScript FFI) work directly from the PureScript Registry with no override.
- **Libraries with JavaScript FFI** (`prelude`, `effect`, `console`, `arrays`, `strings`, `aff`, `argonaut-core`, `simple-json`, `node-*`, ...) use their official `phpurs-*` PHP port under `workspace.extraPackages` in `spago.yaml`, then `spago fetch` once (or local `path:` checkouts with zero Spago).
- Core ports (including `Aff` and `UUID`) require **zero Composer**, and `--main` warns upfront on any missing PHP FFI binding. See the **[Libraries guide](docs/libraries.md)** for the pinned ports and a copy-pasteable `extraPackages` snippet.

## Why phpurs?

PHP powers a huge share of web backends and existing production infrastructure, and teams running on PHP shouldn't have to give up PureScript's type system or pay a runtime penalty. `phpurs` brings PureScript to fast, readable PHP 8.4+ without giving up iteration speed:

- **Fast on PHP JIT**: faster than `purs` JS and hand-written imperative PHP across the full benchmark suite.
- **Native PHP Fibers behind `Aff`**: `Effect.Aff` works out of the box on a built-in pure-PHP Fiber scheduler (no Composer required) and automatically shares `Revolt\EventLoop` whenever Amp v3 (`amphp/postgres`, `amphp/http-client`, `amphp/http-server`) is installed.
- **Fast incremental compilation and flexible deploys**: faster than [Iris](https://github.com/purefunctor/purescript-iris) in both `--dev` and release, with persistent early-cutoff caching, `--watch` mode, modular or single-file `--bundle-only` output, and zero-ceremony Composer integration.
- **Ergonomic, idiomatic PHP 8 FFI**: bind ordinary `strict_types` PHP functions, `Amp\Cancellation`, and associative arrays directly, with no `$exports` or async boilerplate.
- **Zero Node.js, zero npm, zero `purs`**: just `phpurs` and PHP `8.4+`.
- **Production-ready (`v1.4.0`)**: validated across the upstream PureScript fixture suite, codegen and FFI suites, `phpurs-*` library ports, a runnable HTTP + SQLite API, and a real production app ([Quality record](docs/quality.md) · [Publication scope](docs/publication-scope.md)).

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
- **Reserved PHP keywords** can be exported cleanly with `#[\PhpursExport('...')]`, and legacy `$exports[...]` fragments remain supported.

**Built for multi-backend PureScript.** Because `Effect` and `EffectFnAff` are standard PureScript contracts, each backend maps them to its own native async and cancellation model: `() =>` thunks, callbacks, and a manual `AbortController` canceler in JS, versus Revolt Fibers and `Amp\Cancellation` in PHP.

**Using Composer packages:** pure PureScript apps (including `Aff`) require zero Composer. To call external PHP libraries such as `amphp/http-client` or `league/commonmark`, run `composer require <vendor/package>` in your project root and compile normally (`phpurs --main Main`): generated entrypoints automatically require `vendor/autoload.php` when present, `phpurs-aff` delegates automatically to `Revolt\EventLoop` once loaded, and `phpurs` warns at compile time if `vendor/` or a referenced package is missing.

Your `.php` and `.js` files can live side by side next to the exact same `.purs` module, and your `.php` file remains standard PHP 8 you can lint (`php -l`), analyze with PHPStan/Psalm, and unit-test directly with PHPUnit or Pest. See the [PHP FFI guide](docs/ffi-idiomatic.md), [Hello FFI](examples/hello-ffi/README.md), [Composer FFI](examples/composer-ffi/README.md), and the [Composer Quickstart](docs/quickstart.md#4-use-composer-packages-and-aff-php-fibers-revolt).

## Guides

| I want to… | Read |
| --- | --- |
| Build my first app (zero-dep, libraries, Composer) | [Quickstart](docs/quickstart.md) · [phpurs-starter](https://github.com/0x000000000000000000001/phpurs-starter) |
| Use PureScript libraries (`phpurs-*` ports & `extraPackages`) | [Libraries guide](docs/libraries.md) |
| Migrate an existing JS PureScript project | [Migration guide](docs/migration.md#from-a-purescript-javascript-project) |
| Call PHP libraries from PureScript | [PHP FFI guide](docs/ffi-idiomatic.md) · [Runtime ABI](docs/ffi-contract.md) |
| Browse runnable examples | [Hello World](examples/hello-world/README.md) · [Hello FFI](examples/hello-ffi/README.md) · [Composer FFI](examples/composer-ffi/README.md) · [Task list API](examples/task-list-api/README.md) ([all](examples/README.md)) |
| Deploy to production PHP | [Deployment models](docs/deployment.md) (Amp/Revolt, PHP-FPM, FrankenPHP, OPcache JIT) |
| Look up CLI flags, `--watch`, `--bundle`, or Nix | [CLI reference](docs/cli.md) · [Nix guide](docs/nix.md) |
| Check limitations or diagnose an error | [Limitations](docs/limitations.md) · [Troubleshooting](docs/troubleshooting.md) |
| Understand quality, releases, or compiler internals | [Quality record](docs/quality.md) · [Architecture](docs/architecture.md) · [All docs](docs/index.md) |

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
npm run build:native            # Autonomous native binary (via purust + Rust)
npm run check                   # Format, conventions, docs, shell, goldens, and codegen tests
```

Contributions are very welcome (**AI-assisted contributions accepted**). See [development](docs/development.md), [contributing](CONTRIBUTING.md), [tools](tools/README.md), [libraries](docs/libraries.md), and [source manifest](bootstrap-sources.json).

## Credits and license

Built on [mu](https://github.com/0x000000000000000000001/mu) and [Arista's purescript-backend-optimizer](https://github.com/aristanetworks/purescript-backend-optimizer), inspired by [purescript-native](https://github.com/andyarvanitis/purescript-native) and [gopurs](https://github.com/0x000000000000000000001/gopurs).

[MIT license](LICENSE) · [NOTICE](NOTICE) · [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) · [SECURITY.md](SECURITY.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
