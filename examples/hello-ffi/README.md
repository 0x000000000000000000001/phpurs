# hello-ffi

Demonstrates idiomatic PHP 8 FFI in `phpurs` with zero `$exports` boilerplate:

- `declare(strict_types=1);` and a normal PHP `namespace`
- `#[\PhpursExport('empty')]` mapping a PHP constant to a reserved keyword name
- Automatic recursive associative `array` → PureScript `Record` adaptation
- Pure multi-argument functions with automatic currying
- Lazy `Effect Unit` from ordinary `: void` PHP functions
- Private PHP helper functions alongside exported ones

See [Writing Idiomatic PHP FFI](../../docs/ffi-idiomatic.md) for `EffectFnAff`, Revolt Fibers, and `Amp\Cancellation` injection.

## Run

```bash
phpurs --main Main && php output/Main/main.mod.php
```

Or single-file bundle:

```bash
phpurs --main Main --bundle-only && php output/Main/main.bundle.php
```

Expected output:

```text
default: phpurs (v1)
updated: phpurs-php8 (v2)
sum: 42
```
