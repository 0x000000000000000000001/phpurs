# composer-ffi

Demonstrates calling real Composer packages ([`league/commonmark`](https://packagist.org/packages/league/commonmark) and [`amphp/amp`](https://packagist.org/packages/amphp/amp)) from PureScript via idiomatic PHP 8 FFI with **zero Spago dependencies** and **zero Composer plumbing**:

- Standard root [`composer.json`](composer.json) (no `output/composer.json`, no `phpurs/lib-deps` path repository, no `--autoload-path` flag needed)
- Pure FFI function (`renderMarkdown :: String -> String`) backed by `League\CommonMark\CommonMarkConverter`
- Concurrent Fiber execution (`renderConcurrently :: Array Doc -> Effect (Array Rendered)`) using `Amp\async`, `Amp\delay`, and `Amp\Future\await` on `Revolt\EventLoop`
- Automatic associative `array` → PureScript `Record` adaptation and `Effect` callback adaptation
- Compile-time Composer diagnostics if you run `phpurs` before `composer install`

See [Quickstart](../../docs/quickstart.md#4-use-composer-packages-and-aff-php-fibers-revolt) and [Writing Idiomatic PHP FFI](../../docs/ffi-idiomatic.md) for details.

## Run

```bash
composer install
phpurs --main Main
php output/Main/main.mod.php
```

Or single-file bundle:

```bash
phpurs --main Main --bundle-only
php output/Main/main.bundle.php
```

Expected output:

```text
<h1>phpurs + Composer</h1>
[Markdown] <p>Hello from <strong>phpurs</strong> + <code>Composer</code>!</p>
[Async] <p>Rendered concurrently on <em>Revolt Fibers</em> via <code>amphp/amp</code>.</p>
```

## Try the compile-time diagnostics

If you run `phpurs --main Main` *before* `composer install`, `phpurs` warns immediately (`MissingComposerAutoload` and `MissingComposerDependency`) and lists the unfulfilled PHP symbols (`Amp\Future`, `League\CommonMark\CommonMarkConverter`, `Amp\async`, `Amp\delay`, `Amp\Future\await`). Once `composer install` populates `vendor/`, recompiling produces zero warnings and generated entrypoints require `vendor/autoload.php` automatically.
