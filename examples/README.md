# Examples

Self-contained PureScript projects targeting **PHP 8.4+** that compile and run with `phpurs` and `php` (zero Node.js, zero `purs`, zero Spago packages).

Want to scaffold a fresh project right now? Run `phpurs init hello` (see the [Quickstart](../docs/quickstart.md)).

| Example | What it demonstrates |
| --- | --- |
| [hello-world](hello-world/README.md) | Minimal PureScript ADT and tail-recursive `fib` loop calling ordinary PHP 8 functions with zero dependencies. |
| [hello-ffi](hello-ffi/README.md) | Zero-dependency idiomatic PHP 8 FFI: `declare(strict_types=1);`, `namespace`, `#[\PhpursExport('empty')]` constant, associative `array` → PureScript `Record` adaptation, and lazy `Effect`. |
| [composer-ffi](composer-ffi/README.md) | Calling Composer packages (`league/commonmark` + `amphp/amp` on Revolt Fibers) from PureScript with a standard root `composer.json` and automatic `vendor/autoload.php` resolution. |
| [task-list-api](task-list-api/README.md) | Complete HTTP JSON API with PureScript routing/ADTs, SQLite (`PDO`) persistence, graceful `SIGTERM` shutdown, and automated end-to-end tests. |
