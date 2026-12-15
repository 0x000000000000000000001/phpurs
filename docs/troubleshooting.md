# Troubleshooting

Common issues when installing, compiling, or running `phpurs` programs and how to resolve them.

## `Missing PHP FFI export: <Module>.<name>`

**Cause:** A reachable `foreign import` in `<Module>` has no matching `<Module>.php` file or is missing the exported function/constant. `phpurs` also prints compile-time `MissingPhpFfiModule` and `MissingPhpFfiExport` warnings (upgraded to errors with `--strict`) when compiling `.purs` sources.

**Fixes:**
1. Verify that `<Module>.php` sits beside `<Module>.purs` (or pass `--ffi <dir>`).
2. If the module belongs to a PureScript registry library with `.js` FFI (like `Data.Array`, `Effect.Console`, `Effect.Aff`), add the corresponding `phpurs-*` port (and its transitive FFI dependencies) to `workspace.extraPackages` in `spago.yaml` (see the [Libraries guide](libraries.md) and [Migration guide](migration.md)).
3. For PHP reserved keywords (`empty`, `match`, `list`, `array`, `fn`), annotate the PHP declaration with `#[\PhpursExport('empty')]` (see [Writing Idiomatic PHP FFI](ffi-idiomatic.md)).

## `expected N parameters, found M` (static FFI validation error)

**Cause:** In an idiomatic `.php` FFI file, the PHP function's required/max parameter count does not match the PureScript `foreign import` signature.

**Check:**
- `a -> b -> Effect c` expects **2** PHP parameters (the `Effect` thunk is generated automatically).
- `a -> b -> EffectFnAff c` expects **2** PHP parameters, or **3** if the first parameter is typed as `Amp\Cancellation` or `\PhpursCancelToken` (injected automatically).
- `EffectFn3 a b c d` expects **3** PHP parameters.

## `Allowed memory size of 134217728 bytes exhausted`

**Cause:** PHP's default CLI `memory_limit` (`128M`) is too small for a very large single-file `main.bundle.php` or a memory-heavy workload.

**Fix:** Run PHP with a higher memory limit or use modular output:

```bash
php -d memory_limit=512M output/Main/main.bundle.php
# or
php output/Main/main.mod.php
```

## `Class "..." not found` or missing Composer package (`Amp\*`, `Revolt\*`, `PhpAmqpLib\*`, ...)

**Cause:** Your `.php` FFI uses an external PHP library whose Composer package has not been installed, or `vendor/autoload.php` is missing. Generated entrypoints print a runtime Composer hint when a class, interface, trait, or namespaced function is missing, and `phpurs` emits compile-time `MissingComposerAutoload`, `MissingComposerPackage`, and `MissingComposerDependency` warnings during compilation.

**Fix:**
1. Install the package in your project root `composer.json` (`composer require <vendor/package>`).
2. Run `composer install` so `vendor/autoload.php` exists.
3. If your autoloader lives outside the default `vendor/autoload.php`, pass `--autoload-path <path>` to `phpurs`.

## `EffectFnAff` blocks the event loop or never yields

**Cause:** The PHP FFI function calls a blocking PHP library (such as synchronous cURL or blocking sockets) instead of a Revolt/Amp v3 async client, or uses an Amp v3 / Revolt API without `revolt/event-loop` installed.

**Fix:** Pure `Aff` works out of the box on the built-in `\PhpursEventLoop` fallback scheduler. For concurrent network or database I/O, install a Fiber-native Amp v3 / Revolt library via Composer (`amphp/postgres`, `amphp/http-client`, `amphp/http-server`, `thesis/amqp`); once `revolt/event-loop` is autoloaded, `phpurs-aff` switches to `\Revolt\EventLoop` automatically.

## Stale build output or unexpected cache hit

**Fix:** Force a clean rebuild without caches:

```bash
phpurs --force --no-cache --main Main
```

See [Module cache](cache.md) for how cache invalidation works.

## Optimizer rewrite limit exceeded

**Cause:** A highly polymorphic or deeply recursive module hit the default `--rewrite-limit 10000` safety budget.

**Fix:** Raise `--rewrite-limit 25000` and inspect which module triggered the limit (see [Optimizer diagnostics](optimizer-diagnostics.md)).

## `Native compiler not found; falling back to JS host`

**Cause:** In a source checkout, `bin/phpurs-native` has not been built yet, so `bin/phpurs` fell back to `bin/phpurs.js` (Node.js).

**Fix:** Either install a prebuilt release binary with `install.sh`, or run `npm run build:native` in the source checkout.
