# Working on the PHP libraries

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
