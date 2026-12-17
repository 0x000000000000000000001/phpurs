# PureScript libraries (`phpurs-*`)

`phpurs` supports two kinds of PureScript packages:

- **Pure PureScript libraries** (no `foreign import`, or only unused/compiler-intrinsic foreign imports): work out of the box from the standard PureScript Registry with no override.
- **Libraries with JavaScript FFI** (such as `prelude`, `effect`, `console`, `arrays`, `strings`, `aff`, `argonaut-core`, `simple-json`, `node-*`): need their corresponding `phpurs-*` PHP port declared under `workspace.extraPackages` in `spago.yaml`.

## Using `phpurs-*` libraries in your app

### Option A: Spago workspace (recommended for real apps)

Add the `phpurs-*` overrides under `workspace.extraPackages` in `spago.yaml` using the pinned revisions below, then run `spago fetch` once to populate `.spago/` and `spago.lock`:

```bash
spago fetch
phpurs --main Main && php output/Main/main.mod.php
```

Key points:

- You do **not** need `spago build` or an external `purs` binary: `phpurs` reads `spago.lock` and compiles all modules in memory with its embedded `mu` frontend.
- Include transitive FFI dependencies in `workspace.extraPackages` (for example, `strings` depends on `prelude` and `arrays`). Spago only fetches `extraPackages` entries that appear in your transitive `dependencies`, so you can safely paste the full block below or only the subset your project reaches.
- `phpurs --main <Module>` warns at compile time (`MissingPhpFfiModule`, `MissingPhpFfiExport`; errors with `--strict`) if any reachable foreign binding is missing a PHP implementation.
- Core ports (including `phpurs-aff` and `phpurs-uuid`) require **zero Composer**. Runtime PHP extensions still apply: string libraries use `mbstring`, and `js-bigints` uses `gmp`.

### Option B: Local `path:` checkouts (zero Node.js, zero Spago)

Clone the needed `phpurs-*` repositories beside your project and point `workspace.extraPackages.<name>.path` at them (see [Quickstart Option B](quickstart.md#option-b-local-path-checkouts-zero-nodejs-zero-spago)).

> **Note on transitive dependencies without `spago.lock`:** `prelude`, `effect`, and `console` have no external PureScript dependencies, so cloning just those three works standalone. If you add a port that depends on pure PureScript packages (such as `maybe`, `either`, or `tuples`) without a `spago.lock`, you must also clone and list those pure dependencies under `workspace.extraPackages.*.path`. For larger dependency graphs, use Option A (`spago fetch`) so Spago resolves pure Registry packages automatically.

## Available `phpurs-*` ports

<!-- phpurs:libraries-catalog:start -->
Pinned revisions for `v1.4.0` from [`bootstrap-sources.json`](https://github.com/0x000000000000000000001/phpurs/blob/v1.4.0/bootstrap-sources.json) (33 core ports):

<details>
<summary>Copy-pasteable <code>workspace.extraPackages</code> snippet (all 33 pinned core ports)</summary>

```yaml
workspace:
  packageSet:
    registry: 77.10.1
  extraPackages:
    aff:
      git: https://github.com/0x000000000000000000001/phpurs-aff.git
      ref: 35270f465239944a67782a1165acb6d26b85fcda
    argonaut-core:
      git: https://github.com/0x000000000000000000001/phpurs-argonaut-core.git
      ref: d2b45a048cd17a3db45a52a9acbac97b5e5206fb
    arrays:
      git: https://github.com/0x000000000000000000001/phpurs-arrays.git
      ref: ea89e98e92c4b0480c364dc7342cc196aa799b17
    assert:
      git: https://github.com/0x000000000000000000001/phpurs-assert.git
      ref: 07b6aad27da1f4e90dd14bf246dc4e8a2a443769
    avar:
      git: https://github.com/0x000000000000000000001/phpurs-avar.git
      ref: 89381e55bc61bf05865e390ea9f0e84e854763b7
    console:
      git: https://github.com/0x000000000000000000001/phpurs-console.git
      ref: 2fc9cd80aff7a6bde995db050fff7b4436143a62
    datetime:
      git: https://github.com/0x000000000000000000001/phpurs-datetime.git
      ref: f1ea4f251d22012313988eebc60e95bdc8d44a99
    effect:
      git: https://github.com/0x000000000000000000001/phpurs-effect.git
      ref: b6352d88fdf68ed8dc6cb8d19036345ab5287fa7
    enums:
      git: https://github.com/0x000000000000000000001/phpurs-enums.git
      ref: cf0b794cd6e597602f244bca43a0976a7b9dab94
    exceptions:
      git: https://github.com/0x000000000000000000001/phpurs-exceptions.git
      ref: 49f2c2e750ef51c5cea8c7dcf9796ceada1fb1d1
    foldable-traversable:
      git: https://github.com/0x000000000000000000001/phpurs-foldable-traversable.git
      ref: 5dbc3dd8874c6c9817b3c85acb4d89605591bc89
    foreign:
      git: https://github.com/0x000000000000000000001/phpurs-foreign.git
      ref: 6f01ea222c16b1bed2d1c6cdc3f86f8f323db796
    foreign-object:
      git: https://github.com/0x000000000000000000001/phpurs-foreign-object.git
      ref: 0a0c00eaa367f6e719238ce1b72f038809b39080
    functions:
      git: https://github.com/0x000000000000000000001/phpurs-functions.git
      ref: ee0acef45081aae40581e6e251dcd0983b58233a
    integers:
      git: https://github.com/0x000000000000000000001/phpurs-integers.git
      ref: 19da11794ef1c30151e0065d8c6354318e408793
    lazy:
      git: https://github.com/0x000000000000000000001/phpurs-lazy.git
      ref: 18f99c27d55302448908c435acf2c5932c264a56
    math:
      git: https://github.com/0x000000000000000000001/phpurs-math.git
      ref: 9dd8598577eb958039476dc4942ab4f4e7e15665
    now:
      git: https://github.com/0x000000000000000000001/phpurs-now.git
      ref: 0bfebc85115ffa6a39257c1aa725ce1508ce79ba
    nullable:
      git: https://github.com/0x000000000000000000001/phpurs-nullable.git
      ref: d61ddb940715de60105413184f087989f0b177eb
    numbers:
      git: https://github.com/0x000000000000000000001/phpurs-numbers.git
      ref: fe81e43b6c278502a50c79e66b4cb36698a21f18
    ordered-collections:
      git: https://github.com/0x000000000000000000001/phpurs-ordered-collections.git
      ref: 7ce822e37f52d2548f68a4c8abcfa4230486be67
    partial:
      git: https://github.com/0x000000000000000000001/phpurs-partial.git
      ref: d741518f3f385324f88b5de5b2b71223c726c757
    prelude:
      git: https://github.com/0x000000000000000000001/phpurs-prelude.git
      ref: 7082e989ffc76af604cbd5946a9a11546daab17d
    random:
      git: https://github.com/0x000000000000000000001/phpurs-random.git
      ref: 425047037691604efb71731a3699a3d11b3b21b3
    record:
      git: https://github.com/0x000000000000000000001/phpurs-record.git
      ref: e2c55813717a0b2514a8dc90db6fbf1cc55254a8
    refs:
      git: https://github.com/0x000000000000000000001/phpurs-refs.git
      ref: 1166744cc82747cfc2980287908bffcfd4d00b34
    simple-json:
      git: https://github.com/0x000000000000000000001/phpurs-simple-json.git
      ref: c9f01bf63134a87fbd4155dbb723afa54cef3a89
    st:
      git: https://github.com/0x000000000000000000001/phpurs-st.git
      ref: 81ea7c2b98a5177ace7522d641b364ddc73c7919
    strings:
      git: https://github.com/0x000000000000000000001/phpurs-strings.git
      ref: c7e0d311f27e1efed3085e53fc6c088cb7ddef14
    strings-extra:
      git: https://github.com/0x000000000000000000001/phpurs-strings-extra.git
      ref: d072792c1c34c374ee0424c0d47f117e67312be4
    unfoldable:
      git: https://github.com/0x000000000000000000001/phpurs-unfoldable.git
      ref: 39530677256f3b586d8c14ff16adce98d69987fb
    unsafe-coerce:
      git: https://github.com/0x000000000000000000001/phpurs-unsafe-coerce.git
      ref: 51e92a565b8c3091cfdbe51692e79a702d7baf54
    variant:
      git: https://github.com/0x000000000000000000001/phpurs-variant.git
      ref: 885a9debcf8e0f801a8366da4cd608320c626ff5
```

</details>

| Package | Repository | Pinned commit |
| --- | --- | --- |
| `aff` | [phpurs-aff](https://github.com/0x000000000000000000001/phpurs-aff) | `35270f465239` |
| `argonaut-core` | [phpurs-argonaut-core](https://github.com/0x000000000000000000001/phpurs-argonaut-core) | `d2b45a048cd1` |
| `arrays` | [phpurs-arrays](https://github.com/0x000000000000000000001/phpurs-arrays) | `ea89e98e92c4` |
| `assert` | [phpurs-assert](https://github.com/0x000000000000000000001/phpurs-assert) | `07b6aad27da1` |
| `avar` | [phpurs-avar](https://github.com/0x000000000000000000001/phpurs-avar) | `89381e55bc61` |
| `console` | [phpurs-console](https://github.com/0x000000000000000000001/phpurs-console) | `2fc9cd80aff7` |
| `datetime` | [phpurs-datetime](https://github.com/0x000000000000000000001/phpurs-datetime) | `f1ea4f251d22` |
| `effect` | [phpurs-effect](https://github.com/0x000000000000000000001/phpurs-effect) | `b6352d88fdf6` |
| `enums` | [phpurs-enums](https://github.com/0x000000000000000000001/phpurs-enums) | `cf0b794cd6e5` |
| `exceptions` | [phpurs-exceptions](https://github.com/0x000000000000000000001/phpurs-exceptions) | `49f2c2e750ef` |
| `foldable-traversable` | [phpurs-foldable-traversable](https://github.com/0x000000000000000000001/phpurs-foldable-traversable) | `5dbc3dd8874c` |
| `foreign` | [phpurs-foreign](https://github.com/0x000000000000000000001/phpurs-foreign) | `6f01ea222c16` |
| `foreign-object` | [phpurs-foreign-object](https://github.com/0x000000000000000000001/phpurs-foreign-object) | `0a0c00eaa367` |
| `functions` | [phpurs-functions](https://github.com/0x000000000000000000001/phpurs-functions) | `ee0acef45081` |
| `integers` | [phpurs-integers](https://github.com/0x000000000000000000001/phpurs-integers) | `19da11794ef1` |
| `lazy` | [phpurs-lazy](https://github.com/0x000000000000000000001/phpurs-lazy) | `18f99c27d553` |
| `math` | [phpurs-math](https://github.com/0x000000000000000000001/phpurs-math) | `9dd8598577eb` |
| `now` | [phpurs-now](https://github.com/0x000000000000000000001/phpurs-now) | `0bfebc85115f` |
| `nullable` | [phpurs-nullable](https://github.com/0x000000000000000000001/phpurs-nullable) | `d61ddb940715` |
| `numbers` | [phpurs-numbers](https://github.com/0x000000000000000000001/phpurs-numbers) | `fe81e43b6c27` |
| `ordered-collections` | [phpurs-ordered-collections](https://github.com/0x000000000000000000001/phpurs-ordered-collections) | `7ce822e37f52` |
| `partial` | [phpurs-partial](https://github.com/0x000000000000000000001/phpurs-partial) | `d741518f3f38` |
| `prelude` | [phpurs-prelude](https://github.com/0x000000000000000000001/phpurs-prelude) | `7082e989ffc7` |
| `random` | [phpurs-random](https://github.com/0x000000000000000000001/phpurs-random) | `425047037691` |
| `record` | [phpurs-record](https://github.com/0x000000000000000000001/phpurs-record) | `e2c55813717a` |
| `refs` | [phpurs-refs](https://github.com/0x000000000000000000001/phpurs-refs) | `1166744cc827` |
| `simple-json` | [phpurs-simple-json](https://github.com/0x000000000000000000001/phpurs-simple-json) | `c9f01bf63134` |
| `st` | [phpurs-st](https://github.com/0x000000000000000000001/phpurs-st) | `81ea7c2b98a5` |
| `strings` | [phpurs-strings](https://github.com/0x000000000000000000001/phpurs-strings) | `c7e0d311f27e` |
| `strings-extra` | [phpurs-strings-extra](https://github.com/0x000000000000000000001/phpurs-strings-extra) | `d072792c1c34` |
| `unfoldable` | [phpurs-unfoldable](https://github.com/0x000000000000000000001/phpurs-unfoldable) | `39530677256f` |
| `unsafe-coerce` | [phpurs-unsafe-coerce](https://github.com/0x000000000000000000001/phpurs-unsafe-coerce) | `51e92a565b8c` |
| `variant` | [phpurs-variant](https://github.com/0x000000000000000000001/phpurs-variant) | `885a9debcf8e` |
<!-- phpurs:libraries-catalog:end -->

Additional ecosystem ports (`catenable-lists`, `free`, `js-bigints`, `js-date`, `js-promise`, `js-promise-aff`, `js-uri`, `node-buffer`, `node-event-emitter`, `node-fs`, `node-http`, `node-net`, `node-path`, `node-process`, `node-streams`, `quickcheck`, `run`, `spec`, `uuid`, `yoga-json`) are also published under `https://github.com/0x000000000000000000001/phpurs-<name>`. Default branch names follow each upstream PureScript repository (`master` for older core packages such as `prelude`, `effect`, `console`; `main` for newer packages such as `aff`).

## Working on the PHP libraries

The sibling `phpurs-*` repositories contain PureScript libraries and their PHP
foreign implementations. Their upstream API documentation remains useful; PHP
runtime behavior is defined by each module's `.php` file and its PHP tests.

## Checkout and toolchain

Keep the compiler and libraries beside each other:

```text
phpurs/
  phpurs/             # compiler, shared test runner and formatters
  phpurs-prelude/
  phpurs-aff/
  phpurs-arrays/
  ...
```

Build the compiler with `npm run build:native` (autonomous native binary) or
`npm run build` (Node.js host) in its checkout. Libraries and standalone
applications compile directly through embedded `mu` without `purs` or Node.js
(see the [README](../README.md)) using Spago and PHP 8.4 or newer. See the
[compiler development guide](development.md) for compiler host setup.

Core `phpurs-*` libraries (including `phpurs-aff` and `phpurs-uuid`) require no
Composer dependencies. `phpurs-aff` uses its built-in pure-PHP Fiber scheduler
by default and delegates to `\Revolt\EventLoop` automatically when Revolt is
loaded via Composer (for example when testing Amp/Revolt integration). PHP
extensions are still part of the runtime requirements: string libraries use
`mbstring`, and BigInt uses `gmp`. Package READMEs describe
implementation-specific capabilities and limits, especially the Node API ports.

## Running tests

From inside any `phpurs-*` library repository (each repo also runs these steps
in `.github/workflows/ci.yml` on PHP 8.4 and 8.5):

```sh
spago fetch
phpurs --spago-test --main Test.Main --output output --bundle
php -d memory_limit=512M output/Test.Main/main.mod.php
php -d memory_limit=512M output/Test.Main/main.bundle.php
```

From the compiler checkout, use the autonomous sibling library runner (which
rewrites `phpurs-*` `git:` entries in `spago.yaml` to local sibling checkouts,
runs optional `test/ffi.php` suites, and executes both modular and bundled PHP):

```sh
npm run test:libraries                # default core subset
npm run test:libraries -- --all       # all 52 sibling phpurs-* library suites
npm run test:libraries -- arrays aff  # specific package(s)
```

PHP runs with a 512 MiB memory limit (and `--jit` enables OPcache JIT when
requested). A package's optional `test/ffi.php` runs before the generated
`Test.Main` entrypoint, and `phpurs-aff` verifies its `ALL TESTS FINISHED`
completion marker so a prematurely stopped event loop cannot appear successful.
Errors from dependency fetching, direct FFI tests, compilation, or execution
fail the runner.

## Source organization and formatting

- Keep PureScript module paths and adjacent PHP FFI paths aligned.
- Prefer idiomatic PHP 8 functions (see [Writing idiomatic PHP FFI](ffi-idiomatic.md))
  when writing new FFI modules, and avoid leaking compiler-internal `phpurs*`
  identifiers unless required by a documented runtime contract. Legacy `$exports`
  modules remain supported and must keep their keys and calling conventions
  aligned with `foreign import` declarations.
- Use named local helpers or class methods for distinct responsibilities.
  Keep scheduling, cancellation and callback ordering explicit in async code.
- PHPurs embeds a foreign file inside a module-local closure. A relative
  `require` of a new implementation file does not automatically ship that file
  with generated output. Keep a module's runtime self-contained unless the
  compiler explicitly supports the added dependency.
- Keep runtime sources, direct PHP tests and generated output separate. Preserve
  upstream JavaScript implementations and PureScript APIs when maintaining a
  PHP port.

The compiler checkout pins Prettier and its PHP plugin. From that checkout:

```sh
npm run format:packages -- phpurs-aff  # one sibling
npm run format:packages               # all sibling PHP sources and tests
npm run format:packages:check         # check without modifying
```

The formatter selects tracked and new non-ignored PHP files under `src`, `test`
and `tests`. It never traverses `vendor`, generated outputs
or scratch directories. PHP uses four-space indentation and a target width of
100 columns. PureScript retains each package's upstream formatting conventions.

Three sources have an additional compiler contract: `Data.Semiring.php`,
`Data.Array.php` and `Data.Foldable.php`. The optimizer recognizes reviewed exact
byte hashes in `Phpurs.Foreign.NativeCallbacks` and `Phpurs.Foreign.Traversals`; even
formatting changes their identity. When changing these files, verify the
semantic contract and update the reviewed hashes and regression coverage. The
compiler accepts both the original and the formatted versions from this cleanup.
Unrecognized sources conservatively use ordinary FFI calls.

For a refactor, run `php -l`, the relevant direct FFI regression, and the
package/consumer suite. Compare observable results and failures before and
after when restructuring stateful or asynchronous code. Performance claims
need the official baselines in `altbak.pub/README.md`.

## Runtime ABI

Generated PHP relies on the versioned helpers documented in
[ffi-contract.md](ffi-contract.md).
