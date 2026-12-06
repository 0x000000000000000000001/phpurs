<p align="center">
  <img src="assets/phpurs-logo-badge.png" alt="phpurs logo" height="80" />
</p>

<h1 align="center">🐘<br>phpurs (WIP)</h1>

<p align="center">
  Compile PureScript to <strong>PHP 8.4+</strong> and <strong>Composer-ready apps</strong>.
</p>

<p align="center">
  <strong>PureScript's type system</strong> meets <strong>PHP's hosting, Fibers, and ecosystem</strong>.
</p>

<p align="center">
  <strong>Zero Node.js · Zero <a href="https://github.com/purescript/purescript"><code>purs</code></a> · Just PHP</strong>
</p>

---

> [!NOTE]
> **Experimental.** Featured in [PHP Weekly](https://www.phpweekly.com/archive/2026-07-24.html). Under active development (currently tested on macOS arm64); build from source or with Nix below.

`phpurs` is an **autonomous native binary** embedding the [mu](https://github.com/0x000000000000000000001/mu) micro-compiler,
[`purescript-backend-optimizer`](https://github.com/aristanetworks/purescript-backend-optimizer), and PHP codegen.
It emits typed **PHP 8.4+** modules (or a single-file bundle), collects Composer requirements automatically, and runs `Aff` on native PHP Fibers with Revolt.

## Quick start

Build `phpurs` from source. The native build requires a current
[`gopurs`](https://github.com/0x000000000000000000001/gopurs), its library
checkouts and Go. Initial setup installs the shared PBO/mu sources and the
Spago dependencies:

```bash
git clone https://github.com/0x000000000000000000001/phpurs.git && cd phpurs
./bin/setup
npm ci                      # Also builds the optional Node.js host
npm run check:toolchain
npm run build:native        # Builds bin/phpurs-native; add bin/ to your PATH
```

Once dependencies are available, the native build and application compilation
run without Node.js or `purs`. See [development](docs/development.md) for
checkout locations and build options.

In an existing [Spago](https://github.com/purescript/spago) project (using `phpurs-*` ports in `spago.lock` or local `path:` overrides):

```bash
phpurs --main Main && php output/Main/main.mod.php                   # Modular PHP (default)
phpurs --main Main --bundle-only && php output/Main/main.bundle.php  # Single-file bundle
```

Keep your existing PureScript IDE/LSP setup (see [Editor and LSP](#editor-and-lsp)).

<details>
<summary>Composer integration, Nix, other build options, or Node.js host</summary>

```bash
# Isolate caches and generated PHP in a custom directory (default: output)
phpurs --output build --main Main

# Wire a Composer autoloader into generated entrypoints
phpurs --main Main --autoload-path vendor/autoload.php

# Compile from pre-generated TAST CoreFn instead of embedded mu
phpurs --from-corefn --main Main

# Build the Node.js host or enter its development shell with Nix
nix build .#default
nix develop

# Optional Node.js host instead of the native binary
npm ci && PHPURS_JS=1 ./bin/phpurs --help
```

- **Composer dependencies:** `phpurs` emits `output/composer.json` (`phpurs/lib-deps`); reference `output` as a Composer path repository and pass `--autoload-path vendor/autoload.php`.
- **All CLI flags:** run `phpurs --help`.

</details>

## Performance

Lower is better. Measured on Apple M4 Pro (macOS arm64, PHP 8.4 Zend JIT, Node 24 / V8). Full results in [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub).

> **No benchmark overfitting:** Every performance improvement driven by [altbak.pub](https://github.com/0x000000000000000000001/altbak.pub) is grounded in empirical profiling and implemented as a general, semantics-preserving pass in `phpurs`, `purescript-backend-optimizer`, or `mu`—never a narrow pattern match tailored to a single test. Benchmarks serve as diagnostic probes to uncover structural bottlenecks so gains carry over to real-world programs.

### Runtime

**1.7× faster than `purs` JS** and **3× faster than hand-written imperative PHP** across the first 14 core benchmarks *(14 of 106 measured so far)*.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-runtime-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-runtime-light.svg">
  <img alt="Runtime comparison (14 core tests): phpurs vs C, JavaScript, and PHP FFI (lower is better)" src="docs/assets/bench-runtime-light.svg">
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

<sub>Source table: [PHP core benchmarks (14/106)](https://github.com/0x000000000000000000001/altbak.pub#php) · [Optimization audit](audit/2026-09-08/r10-integrated/report.md)</sub>

## Guides

| I want to… | Read |
| --- | --- |
| Try a starter project | [phpurs-starter](https://github.com/0x000000000000000000001/phpurs-starter) |
| Call PHP libraries & write FFI (`$exports`, Composer, Fibers) | [PHP runtime ABI](docs/ffi-contract.md) · [PHP libraries guide](docs/libraries.md) |
| Look up CLI flags (`--bundle`, `--autoload-path`, …) | Run `phpurs --help` |
| Understand caching, build profiling & `.purmeta` | [Module cache](docs/cache.md) · [Build profile](docs/build-profile.md) · [Purmeta profile](docs/purmeta-profile.md) |
| Diagnose optimizer or FFI errors | [Optimizer diagnostics](docs/optimizer-diagnostics.md) |
| Understand the compiler internals | [Architecture](docs/architecture.md) · [Compiler guide](docs/compiler.md) · [All docs](docs/index.md) |

## Editor and LSP

`phpurs` does not replace your editor's LSP. Keep using [`purescript-language-server`](https://github.com/nwolverson/purescript-language-server) (`purs ide`) or `purescript-analyzer` (`iris`) in VS Code, Cursor, Neovim, Emacs, Helix, or Zed.

- **PHP-only FFI projects (no `.js` files):** set `"purescript.codegenTargets": ["corefn"]` in your editor's LSP settings (for example `.vscode/settings.json`). This stops `purs ide` from requiring `.js` FFI modules; `phpurs` ignores upstream non-TAST `corefn.json` files automatically so both tools coexist cleanly in `output/` (or pass `--output <dir>` to isolate generated files and caches).
- **Build from your editor:** wire `phpurs` directly as your LSP build command (`phpurs` emits `purs`-compatible `--json-errors` diagnostics):

```json
{
  "purescript.codegenTargets": ["corefn"],
  "purescript.buildCommand": "phpurs --json-errors --main Main"
}
```

## Development

```bash
npm run build:native   # Rebuild the native host (mu + PBO + phpurs via gopurs)
npm run build          # Rebuild the Node.js host (bin/phpurs.js)
npm run check          # Formatting, structure, docs, build, golden, codegen tests
npm run test:tast-smoke # Compile and run a fixture with the local TAST fork
```

See [development](docs/development.md), [contributing](CONTRIBUTING.md), [conventions](docs/conventions.md), and [PHP libraries](docs/libraries.md).

## Credits and license

Built on [mu](https://github.com/0x000000000000000000001/mu) and [Arista's purescript-backend-optimizer](https://github.com/aristanetworks/purescript-backend-optimizer), compiled natively with [gopurs](https://github.com/0x000000000000000000001/gopurs), inspired by [purescript-native](https://github.com/andyarvanitis/purescript-native) ([dev log](https://discourse.purescript.org/t/leveraging-70-of-the-web-a-php-backend-for-purescript/5340)).

[MIT license](LICENSE) · [CHANGELOG.md](CHANGELOG.md)
