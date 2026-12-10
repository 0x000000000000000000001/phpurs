# Production PHP deployment models

`phpurs` compiles PureScript into standard PHP 8.4+ code that runs across every
major PHP runtime model. Because PureScript values are immutable and side
effects are isolated inside `Effect`/`Aff`, choosing a deployment model comes
down to how your PHP host manages process lifetime and I/O concurrency.

## 1. Long-running async worker (Amp v3 / Revolt Fibers, recommended for APIs & workers)

This is the primary model for `Effect.Aff` applications (`amphp/http-server`,
`amphp/postgres`, `amphp/http-client`, `thesis/amqp`):

- One long-lived PHP process boots once, loads all generated modules (or
  `main.bundle.php`), compiles hot paths with Zend OPcache JIT, and serves
  concurrent requests/messages cooperatively on `Revolt\EventLoop`.
- Generated entrypoints (`main.mod.php` / `main.bundle.php`) automatically
  require `vendor/autoload.php` when present and drain `\Revolt\EventLoop::run()`
  (or the built-in `\PhpursEventLoop::run()` fallback when Revolt is not loaded)
  after `main()` returns.
- Never call blocking C extensions (such as synchronous cURL or blocking
  sockets) inside `EffectFnAff` callbacks; use Amp v3 / Revolt-native libraries
  and accept an optional leading `Amp\Cancellation $cancel` parameter so `Aff`
  timeouts and `parOneOf` cancel in-flight I/O cleanly.

Recommended CLI/JIT flags:

```bash
php -d memory_limit=512M \
    -d opcache.enable_cli=1 \
    -d opcache.jit=tracing \
    -d opcache.jit_buffer_size=128M \
    output/Main/main.mod.php
```

## 2. Classic PHP-FPM (shared-nothing per HTTP request)

Each HTTP request runs in a fresh PHP request lifecycle with zero shared
mutable memory across requests:

- Prefer **modular output** (`phpurs --main Main --autoload-path vendor/autoload.php`)
  with `opcache.enable=1` and `opcache.validate_timestamps=0` in production so
  PHP-FPM caches compiled opcodes in shared memory without reparsing a huge
  single-file bundle on every request.
- Keep `opcache.jit=tracing` and `opcache.jit_buffer_size=128M` enabled in
  `php.ini` for CPU-intensive PureScript logic.
- Avoid long-running background Fibers; keep request handlers synchronous or
  ensure every `Aff` resolves before sending the HTTP response.

## 3. FrankenPHP / RoadRunner worker mode

Worker mode keeps a PHP process alive across multiple HTTP requests while
invoking a per-request handler callback:

- **Compiler-generated CAFs and singletons (`$GLOBALS['__phpurs_caf_*']`,
  `::$instance`, module `$GLOBALS['Mod_fn']`) are pure and immutable.** They
  are safe to keep warm across requests and significantly reduce per-request
  allocation overhead.
- **Keep request state out of PHP global variables and FFI `static` caches.**
  Pass per-request context (request records, `Effect.Ref`, database pools,
  cancellation tokens) explicitly as PureScript function parameters rather than
  storing request-scoped data in `$GLOBALS` or static PHP properties inside
  `.php` FFI files.
- **Dispose per-request resources in `finally` / `bracket`.** When using
  `Revolt\EventLoop` inside a worker loop, cancel any per-request timers or
  subscriptions before returning the HTTP response so handlers do not leak
  across requests.

## Modular output vs single-file bundle

| Mode | Command | Best for |
| --- | --- | --- |
| Modular (default) | `phpurs --main Main` | PHP-FPM, FrankenPHP, large apps (> 500 modules) with OPcache |
| Single-file bundle | `phpurs --main Main --bundle-only` | CLI tools, cron jobs, portable single-artifact deploys |

When deploying with Composer packages, commit your root `composer.json` and
`composer.lock`, run `composer install --no-dev --optimize-autoloader` and
`phpurs --main Main`, and ship `output/` alongside `vendor/` (pass
`--autoload-path <path>` only if your autoloader is not at `vendor/autoload.php`).
