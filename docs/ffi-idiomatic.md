# Writing Idiomatic PHP FFI

Implement a PureScript `foreign import` with ordinary PHP `function` or `const`
declarations in a `.php` file beside its `.purs` module, with **no `$exports`
boilerplate**, no manual currying, no `Effect` thunks, and no manual
`$onError`/`$onSuccess`/canceler closures for `EffectFnAff`.

`declare(strict_types=1);`, `namespace`, `use` imports, helper functions,
classes, and PHP 8 attributes are all allowed in idiomatic PHP FFI files.
`phpurs` isolates the file inside a dedicated `<Module>\Ffi` namespace during
code generation (in both modular and `--bundle` output), so the source `.php`
file stays valid standalone PHP for PHPStan, PHPUnit, and IDE tooling.

Legacy `$exports[...]` and top-level `return [...]` fragments remain 100%
supported; see [PHP runtime ABI](ffi-contract.md) for the low-level contract
and standalone `\phpurs_*` primitives.

## Choose the PureScript contract first

Every idiomatic PHP FFI binding follows the PureScript return type from
`tcorefn`/`mu`:

| Contract | PureScript import | Ordinary PHP implementation | Bridge behavior |
| --- | --- | --- | --- |
| **Constant** | `answer :: Int` | `const answer = 42;` or `function answer(): int` | Evaluated once; records/arrays adapted automatically |
| **Pure** | `add :: Int -> Int -> Int` | `function add(int $a, int $b): int` | Direct unboxed call with auto-currying |
| **Sync `Effect`** | `logLine :: String -> Effect Unit` | `function logLine(string $msg): void` | Wrapped lazily as an `Effect` thunk; `void` maps to `Unit` |
| **Uncurried `EffectFnN` / `FnN`** | `mkClient :: EffectFn3 String String String Client` | `function mkClient(string $r, string $k, string $s): Client` | Direct uncurried N-arg callable; `void` maps to `Unit`; `Effect` callbacks auto-execute |
| **Async `EffectFnAff`** | `fetch :: String -> EffectFnAff String` | `function fetch(string $url): string` | Runs on a Revolt Fiber; `\Throwable` rejects `Aff`; records adapted |
| **Async + Amp cancellation** | `query :: String -> EffectFnAff (Array Foreign)` | `function query(Cancellation $cancel, string $sql): array` | Leading `Amp\Cancellation` injected and wired to `Aff` cancel |
| **Async + native cancellation** | `poll :: Int -> EffectFnAff String` | `function poll(\PhpursCancelToken $cancel, int $ms): string` | Leading `\PhpursCancelToken` injected (zero Amp dependency) |
| **Typed callback** | `onMessage :: (String -> Effect Unit) -> Effect Unit` | `function onMessage(callable $cb): void { $cb('hi'); }` | `Effect`-returning callbacks auto-execute when invoked |
| **Binary bytes** | `compress :: ArrayBuffer -> Uint8Array` | `function compress(string $raw): string` | `Data.ArrayBuffer.Types.ArrayBuffer` and `Uint8Array` (`ArrayView Uint8`) map directly to raw binary PHP `string` (no UTF-8 conversion) |

## Side-by-side example

```purescript
-- src/Greet.purs
module Greet where

import Prelude
import Effect (Effect)
import Effect.Aff (Aff)
import Effect.Aff.Compat (EffectFnAff, fromEffectFnAff)

foreign import greet :: String -> String
foreign import logLine :: String -> Effect Unit
foreign import fetchTitleImpl :: String -> EffectFnAff { title :: String, bytes :: Int }

fetchTitle :: String -> Aff { title :: String, bytes :: Int }
fetchTitle url = fromEffectFnAff (fetchTitleImpl url)
```

```php
<?php
// src/Greet.php
declare(strict_types=1);

use Amp\Cancellation;
use Amp\Http\Client\HttpClientBuilder;
use Amp\Http\Client\Request;

function greet(string $name): string
{
    return "Hello from {$name}";
}

function logLine(string $msg): void
{
    echo $msg . PHP_EOL;
}

function fetchTitleImpl(Cancellation $cancel, string $url): array
{
    $client = HttpClientBuilder::buildDefault();
    $response = $client->request(new Request($url), $cancel);
    $body = $response->getBody()->buffer($cancel);
    if ($body === '') {
        throw new \RuntimeException("Empty body from {$url}");
    }
    return ['title' => extractTitle($body), 'bytes' => strlen($body)];
}

function extractTitle(string $html): string
{
    return preg_match('/<title>(.*?)<\/title>/is', $html, $m) ? trim($m[1]) : '';
}
```

Notice what disappeared compared to a legacy `$exports[...]` fragment:

- No `$exports[...] = static function (...) use (...)` wrappers.
- No `$runAsync` helper or manual `$onError`/`$onSuccess`/`$cancel` boilerplate.
- No manual `\Amp\async(...)`: Amp v3 APIs suspend the Revolt Fiber started by `phpurs` transparently.
- No manual `(object) [...]` cast: returning a plain PHP associative array for a PureScript `Record` (even inside `EffectFnAff`!) is adapted automatically.
- `extractTitle` is an ordinary private PHP helper function, with no `$extractTitle = static function (...) use (...)`.

## Binary byte buffers (`ArrayBuffer` and `Uint8Array`)

`Data.ArrayBuffer.Types.ArrayBuffer` and `Data.ArrayBuffer.Types.Uint8Array`
(`Data.ArrayBuffer.Types.ArrayView Data.ArrayBuffer.Types.Uint8`) map directly
to raw binary PHP `string` values in both pure and `Effect` / `EffectFnAff`
idiomatic FFI functions.

Because PHP strings are native byte arrays, `phpurs` passes and returns binary
buffers without UTF-8 encoding or lossy conversion on bytes `\x00`..`\xff`.
Declare `string` parameter and return type-hints directly in PHP and call
binary PHP APIs (`gzcompress`, `sodium_*`, `hash(..., true)`, `imagepng`, etc.)
with zero wrapping:

```php
<?php
declare(strict_types=1);

function sha256Raw(string $bytes): string
{
    return \hash('sha256', $bytes, true);
}
```

## Calling Composer packages

Pure PureScript projects (including `Aff` and `UUID`) need no `composer.json`. When your `.php` FFI uses external PHP packages (`amphp/http-client`, `amphp/postgres`, `league/commonmark`, `aws/aws-sdk-php`, etc.), install them in a standard root `composer.json`:

```bash
composer require amphp/http-client
phpurs --main Main
php output/Main/main.mod.php
```

Generated entrypoints automatically resolve and require `vendor/autoload.php` relative to `--output` (pass `--autoload-path <path>` to override and fail fast if missing), and `phpurs` checks your `composer.json`, `vendor/composer/installed.json`, and `.php` FFI namespace references at compile time (`MissingComposerAutoload`, `MissingComposerPackage`, `MissingComposerDependency`). See [examples/composer-ffi](../examples/composer-ffi/README.md) for a complete runnable project.

## Async operations and cancellation

For `EffectFnAff` imports:

1. Construction does not run the PHP function; every `fromEffectFnAff` execution starts fresh work.
2. Execution is queued on `\Revolt\EventLoop::queue` when Revolt is loaded, otherwise on `phpurs-aff`'s built-in `\PhpursEventLoop::queue` Fiber scheduler (falling back to synchronous execution only when neither event loop is loaded). Any Amp v3 or Revolt suspending call works transparently inside the function.
3. Uncaught `\Throwable` exceptions reject the `Aff` fiber; returned values resolve it after applying record/value conversion.
4. **One winner:** once the operation resolves, rejects, or is cancelled by `Aff`, subsequent outcomes are ignored.
5. **Cancellation injection:** if the PHP function's first parameter is typehinted as `Amp\Cancellation` (including via a `use Amp\Cancellation;` alias) or `\PhpursCancelToken`, `phpurs` injects it automatically without counting it as a PureScript argument (and passes static cancellation metadata to `\phpurs_aff`, avoiding reflection overhead at runtime):
   - `\PhpursCancelToken` works with zero external packages (`$cancel->isCancelled()`, `$cancel->throwIfCancelled()`, `$cancel->onCancel(fn() => ...)`, `$cancel->offCancel($id)`, `$cancel->toAmp()`).
   - `Amp\Cancellation` lazily bridges through `\Amp\DeferredCancellation` when `amphp/amp` is installed.

## Reserved names and PHP 8 attributes

PHP function names are case-insensitive and cannot use reserved keywords such as `match`, `list`, `array`, or `empty`. Use `#[PhpursExport('purescriptName')]` (or `#[Export('purescriptName')]`) to map any PHP function or `const` to a specific PureScript `foreign import`:

```php
<?php

#[PhpursExport('match')]
function matchPattern(string $pattern, string $input): bool
{
    return preg_match($pattern, $input) === 1;
}

#[PhpursExport('empty')]
const EMPTY_MAP = [];
```

## Typed callbacks

When a PureScript `foreign import` accepts a callback parameter:

- `a -> Effect b` (including multi-argument `a -> b -> Effect c`) is adapted so calling `$cb($a, $b)` in PHP automatically executes the returned `Effect`.
- `Effect a` (0-arg callback) is adapted so calling `$cb()` executes the effect directly.
- `EffectFn1`..`EffectFn10` and pure `a -> b` functions are already directly callable as `$cb($a, $b)`.

## Low-level `\phpurs_*` primitives (event callbacks & legacy `$exports`)

For event-driven watchers (timers, sockets, signals) or when migrating an existing `$exports[...]` file incrementally, `runtime.php` provides standalone helpers:

```php
<?php

// Wrap a throwing/Fiber callable as an EffectFnAff (optional $cancel parameter)
$exports['_closeChannelImpl'] = static fn($ch) => \phpurs_aff(static fn() => $ch->close());

// Synchronous throwing EffectFnAff (no Fiber spawn)
$exports['_decryptImpl'] = static fn($key, $tok) => \phpurs_aff_sync(static fn() => decrypt($key, $tok));

// Event-driven / callback EffectFnAff with one-winner and optional cancel cleanup
$exports['_delayImpl'] = static fn($ms) => \phpurs_aff_callback(static function ($resolve, $reject) use ($ms) {
    $id = \Revolt\EventLoop::delay($ms / 1000, static fn() => $resolve(null));
    return static fn() => \Revolt\EventLoop::cancel($id);
});

// Construct or inspect Maybe / Either values without passing constructors from PureScript
$exports['lookupEnv'] = static fn($name) => \phpurs_from_nullable(getenv($name) ?: null);
```

See [PHP runtime ABI](ffi-contract.md) for the complete reference of runtime helpers.
