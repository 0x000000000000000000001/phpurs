# PHP runtime ABI (version 1)

This page is the stable contract between generated PHP and PHP code written
outside the compiler. `PHPURS_ABI_VERSION` and `phpurs_abi_version()` return
`1`; a change to a representation or helper name below bumps both and the
runtime source, which is part of the compiler backend fingerprint and therefore
invalidates module-cache keys.

## Generated output root

`runtime.php` lives at the output root. It defines `PHPURS_ROOT` and
`phpurs_root()` from its own `__DIR__`; module files live under
`<Module.Name>/index.php` and entrypoints under `bin/`. A module may call
`phpurs_root()` only after requiring `runtime.php`. Entrypoints run before that
require and keep `__DIR__`-relative paths.

## Variants and records

Constructors use `Phpurs_DataN` classes with a public `$tag` and `$value0`…
`$valueN` properties. Read them through the stable accessors, not directly:

```php
$tag = \phpurs_variant_tag($value);
$field = \phpurs_variant_value($value, 0);
$x = \phpurs_record_get($record, 'x');
```

`Maybe` is `Phpurs_Data1` with tag `Just` (field 0) or `Phpurs_Data0` with tag
`Nothing`. `Either` is `Phpurs_Data1` with tag `Left` or `Right` (field 0).
Records are `stdClass` values; `phpurs_record_get` is the stable field reader.
`Effect a` is a zero-argument PHP closure returning `a`; execute it with
`\phpurs_execute_effect($effect)`. `EffectFnAff` is a thenable built by
`\phpurs_promise` and consumed through `then`, as before.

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

- `\phpurs_aff(callable $operation, ?callable $map = null)` — runs `$operation` on a Revolt Fiber (`\Revolt\EventLoop::queue`, or directly when Revolt is absent), rejects on `\Throwable`, optionally maps the result, enforces one-winner semantics, and passes a `\PhpursCancelToken` if `$operation` accepts a parameter.
- `\phpurs_aff_sync(callable $operation, ?callable $map = null)` — synchronous variant without queueing a Fiber (for CPU-only throwing code).
- `\phpurs_aff_callback(callable $start, ?callable $map = null)` — event/callback starter receiving `($resolve, $reject)` and returning an optional cancel cleanup closure `(?$reason) -> void`.
- `\phpurs_aff_map($aff, callable $map)` — maps the resolved payload of an `EffectFnAff` (applied automatically for `Record`/`Array`/`Any` returns).
- `\PhpursCancelToken` — cooperative cancellation token with `isCancelled()`, `getReason()`, `throwIfCancelled()`, `onCancel(callable)`, `offCancel(string)`, `cancel($reason = null)`, and `toAmp()` (lazy `\Amp\DeferredCancellation` bridge when `amphp/amp` is installed).
- `\phpurs_effect(callable $fn)` and `\phpurs_spawn(callable $fn)` — lazy `Effect` thunk wrapper and Revolt background task spawner.

### `Maybe` and `Either` helpers

- `\phpurs_just($value)`, `\phpurs_nothing()`, `\phpurs_from_nullable($value)`, `\phpurs_to_nullable($maybe)` — construct or unwrap `Data.Maybe.Maybe` values (using `\Data\Maybe\Data_Maybe_*` classes when loaded).
- `\phpurs_left($error)`, `\phpurs_right($value)` — construct `Data.Either.Either` values.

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

1. **Idiomatic PHP files** (ordinary top-level `function`/`const` declarations without `$exports[...]` or top-level `return`, with optional `declare(strict_types=1);`, `namespace`, `use` imports, and `#[PhpursExport('name')]`) — see [Writing Idiomatic PHP FFI](ffi-idiomatic.md).
2. **Legacy `$exports` fragments** — an inline FFI fragment returns an array from `$exports`. Each `foreign import`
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
