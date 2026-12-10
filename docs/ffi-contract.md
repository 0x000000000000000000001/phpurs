# PHP runtime ABI (version 1)

This page is the stable contract between generated PHP and PHP code written
outside the compiler. `PHPURS_ABI_VERSION` and `phpurs_abi_version()` return
`1`; a change to a representation or helper name below bumps both and the
runtime source, which is part of the compiler backend fingerprint and therefore
invalidates module-cache keys.

## Generated output root

`runtime.php` lives at the output root. It defines `PHPURS_ROOT` and
`phpurs_root()` from its own `__DIR__`; module files live under
`<Module.Name>/index.php` and entrypoints live at `<Main>/main.mod.php` and
`<Main>/main.bundle.php` (plus an optional `bundle.php` when `--main` is
omitted). A module may call `phpurs_root()` only after requiring `runtime.php`.
Entrypoints run before that require and keep `__DIR__`-relative paths.

## Variants and records

Typed ADT constructors emit `final class Mod_Ctor` with a class constant
`public const TAG = '...'` (plus `public static $instance` for nullary
constructors) and `$value0`...`$valueN` properties; generic `Phpurs_DataN`
classes are emitted only as a fallback when untyped representations are needed.
Read constructors through the stable accessors rather than relying on class
names directly:

```php
$tag = \phpurs_variant_tag($value);
$field = \phpurs_variant_value($value, 0);
$x = \phpurs_record_get($record, 'x');
```

`Maybe` uses `\Data\Maybe\Data_Maybe_Just` (`TAG = 'Just'`, `$value0`) and
`\Data\Maybe\Data_Maybe_Nothing` (`TAG = 'Nothing'`, nullary singleton);
`Either` uses `\Data\Either\Data_Either_Left` (`TAG = 'Left'`, `$value0`) and
`\Data\Either\Data_Either_Right` (`TAG = 'Right'`, `$value0`). Prefer
`\phpurs_just`, `\phpurs_nothing`, `\phpurs_from_nullable`, `\phpurs_to_nullable`,
`\phpurs_left`, and `\phpurs_right` when constructing or unwrapping them in PHP.
Records are `stdClass` values; `phpurs_record_get` is the stable field reader.
`Effect a` is a zero-argument PHP closure returning `a`; execute it with
`\phpurs_execute_effect($effect)`. `EffectFnAff` values are replayable
`($onError, $onSuccess) -> ($cancelError, $onCancelError, $onCancelSuccess)`
callables (built automatically by [idiomatic PHP FFI](ffi-idiomatic.md) or via
the `\phpurs_aff*` helpers below; legacy `PhpursThenable` / `\phpurs_promise`
helpers remain documented under [Legacy Promise/thenable helpers](#legacy-promisethenable-helpers)).

## Callbacks

A PureScript callback received by PHP FFI is **uncurried**: its PHP callable
takes all arguments at once. Call it through `phpurs_apply` so an arity mistake
fails explicitly instead of silently producing a partial closure:

```php
$result = \phpurs_apply($callback, [$a, $b]);
```

`phpurs_apply` accepts a callable and an array, checks the declared parameter
count (variadic functions bypass the check), and throws `TypeError` with the
expected and actual counts. A curried function called with the wrong number of
arguments therefore raises instead of returning a closure.

## Aff operations

### `EffectFnAff` helpers (`Effect.Aff.Compat`)

`EffectFnAff` values are replayable `($onError, $onSuccess) -> ($cancelError, $onCancelError, $onCancelSuccess)` callables. Use the runtime primitives below (or [idiomatic PHP FFI](ffi-idiomatic.md), which generates these wrappers automatically):

- `\phpurs_aff(callable $operation, ?callable $map = null)`: runs `$operation` on a Revolt Fiber (`\Revolt\EventLoop::queue`, or directly when Revolt is absent), rejects on `\Throwable`, optionally maps the result, enforces one-winner semantics, and passes a `\PhpursCancelToken` if `$operation` accepts a parameter.
- `\phpurs_aff_sync(callable $operation, ?callable $map = null)`: synchronous variant without queueing a Fiber (for CPU-only throwing code).
- `\phpurs_aff_callback(callable $start, ?callable $map = null)`: event/callback starter receiving `($resolve, $reject)` and returning an optional cancel cleanup closure `(?$reason) -> void`.
- `\phpurs_aff_map($aff, callable $map)`: maps the resolved payload of an `EffectFnAff` (applied automatically for `Record`/`Array`/`Any` returns).
- `\PhpursCancelToken`: cooperative cancellation token with `isCancelled()`, `getReason()`, `throwIfCancelled()`, `onCancel(callable)`, `offCancel(string)`, `cancel($reason = null)`, and `toAmp()` (lazy `\Amp\DeferredCancellation` bridge when `amphp/amp` is installed).
- `\phpurs_effect(callable $fn)` and `\phpurs_spawn(callable $fn)`: lazy `Effect` thunk wrapper and Revolt background task spawner.

### `Maybe` and `Either` helpers

- `\phpurs_just($value)`, `\phpurs_nothing()`, `\phpurs_from_nullable($value)`, `\phpurs_to_nullable($maybe)`: construct or unwrap `Data.Maybe.Maybe` values (using `\Data\Maybe\Data_Maybe_*` classes when loaded).
- `\phpurs_left($error)`, `\phpurs_right($value)`: construct `Data.Either.Either` values.

### Legacy Promise/thenable helpers

`phpurs_aff_from_operation` builds a replayable `PhpursThenable` (consumed through `then`):

```php
$aff = \phpurs_aff_from_operation(function($resolve, $reject) {
  // start the operation, call exactly one of $resolve/$reject
  return \phpurs_non_cancellable(); // or a canceler closure
});
```

The returned canceler is cooperative and idempotent; calling it after
completion is safe. `phpurs_non_cancellable()` returns a no-op canceler for
operations that cannot be interrupted. A failing operation calls `$reject`
with the error value. Synchronous PHP work still occupies the thread: these
helpers do not make blocking I/O asynchronous.

## Idiomatic PHP files and `$exports`

Two FFI file styles are supported:

1. **Idiomatic PHP files** (ordinary top-level `function`/`const` declarations without `$exports[...]` or top-level `return`, with optional `declare(strict_types=1);`, `namespace`, `use` imports, and `#[PhpursExport('name')]`): see [Writing Idiomatic PHP FFI](ffi-idiomatic.md).
2. **Legacy `$exports` fragments**: an inline FFI fragment returns an array from `$exports`. Each `foreign import`
must have a key with the same name; values are callables or constants allowed
by the foreign type. The compiler validates the fragment before emission: a callable literal with
more parameters than the flattened foreign signature and
`declare(strict_types=1)`/`namespace` are rejected. Keys are checked on a
best-effort basis only: loop-generated tables, aliases and partial fragments
keep runtime demand-driven diagnostics, and extra helper exports are allowed.
A missing key therefore still reports `Missing PHP FFI export:
<Module>.<name>` when the wrapper is first demanded.

Generated wrappers support partial application. Once the declared arguments
are supplied, they call the FFI export once and adapt its result according to
the foreign return type. If a polymorphic result is a function, the wrapper
then forwards any extra arguments to that function. Returned effects remain
deferred until invoked. This compiler calling convention leaves the strict
arity check of `phpurs_apply` unchanged.
