# Migration guide

This guide covers moving an existing PureScript JavaScript project (or legacy `$exports[...]` PHP FFI modules) to `phpurs`.

## From a PureScript JavaScript project

### 1. Keep your PureScript modules intact

Pure PureScript modules (`Data.*`, domain types, `Run`, `Halogen` server-side logic, typeclasses, records, variants) compile directly with `phpurs`. You do not need to fork your `.purs` code unless a module imports Node.js-specific APIs.

### 2. Map JavaScript-FFI dependencies to `phpurs-*` ports

Packages in the PureScript registry that ship `.js` foreign files (`prelude`, `effect`, `console`, `arrays`, `strings`, `aff`, `refs`, `exceptions`, `datetime`, `numbers`, `integers`, `foldable-traversable`, `simple-json`, ...) require their corresponding `phpurs-*` port in `workspace.extraPackages` of your `spago.yaml`. Pure PureScript packages (no JavaScript FFI) work directly from the PureScript Registry with no override.

<!-- phpurs:libraries-migration:start -->
Pinned revisions for `v1.3.1` from [`bootstrap-sources.json`](https://github.com/0x000000000000000000001/phpurs/blob/v1.3.1/bootstrap-sources.json) (see the [Libraries guide](libraries.md) for all 33 pinned core ports):

```yaml
workspace:
  packageSet:
    registry: 77.10.1
  extraPackages:
    prelude:
      git: https://github.com/0x000000000000000000001/phpurs-prelude.git
      ref: 7082e989ffc76af604cbd5946a9a11546daab17d
    effect:
      git: https://github.com/0x000000000000000000001/phpurs-effect.git
      ref: b6352d88fdf68ed8dc6cb8d19036345ab5287fa7
    console:
      git: https://github.com/0x000000000000000000001/phpurs-console.git
      ref: 2fc9cd80aff7a6bde995db050fff7b4436143a62
    arrays:
      git: https://github.com/0x000000000000000000001/phpurs-arrays.git
      ref: ea89e98e92c4b0480c364dc7342cc196aa799b17
    strings:
      git: https://github.com/0x000000000000000000001/phpurs-strings.git
      ref: c7e0d311f27e1efed3085e53fc6c088cb7ddef14
    aff:
      git: https://github.com/0x000000000000000000001/phpurs-aff.git
      ref: 35270f465239944a67782a1165acb6d26b85fcda
```
<!-- phpurs:libraries-migration:end -->

Include transitive FFI dependencies in `workspace.extraPackages` (Spago only fetches entries in your transitive `dependencies`, so you can safely paste the full block from the [Libraries guide](libraries.md)). Run `spago fetch` once to populate `.spago/` and `spago.lock` (no `spago build` needed), then compile with `phpurs --main Main`. Compiling with `--main` warns upfront (`MissingPhpFfiModule` / `MissingPhpFfiExport`, or errors with `--strict`) for any missing PHP FFI binding.

If you maintain both JS and PHP targets in the same repository, keep a dedicated `spago.php.yaml` alongside `spago.js.yaml` (or swap symlinks) so both targets share the exact same `src/` tree. Default branch names match each upstream PureScript repository (`master` on `prelude`/`effect`, `main` on `aff`); pinned commit revisions live in the [Libraries guide](libraries.md) and [`bootstrap-sources.json`](../bootstrap-sources.json).

### 3. Add `.php` companions next to your own `.js` FFI files

Place `<Module>.php` right beside `<Module>.purs` and `<Module>.js`. Both targets coexist cleanly in the same folder:

- `src/Util/Crypto/Hash.purs`: shared PureScript signatures
- `src/Util/Crypto/Hash.js`: Node.js / browser implementation
- `src/Util/Crypto/Hash.php`: idiomatic PHP 8 implementation

Use the same `foreign import` signatures on both targets. For async operations, `Effect.Aff.Compat.EffectFnAff` maps to JavaScript callbacks on JS and to native Revolt Fibers (`\phpurs_aff`) on PHP (see [Writing Idiomatic PHP FFI](ffi-idiomatic.md)).

### 4. Wire Composer dependencies (only if you use external PHP SDKs)

Pure PureScript projects (including `Aff` and `UUID`) need no `composer.json`. If your `.php` FFI calls external PHP SDKs (`amphp/postgres`, `amphp/http-client`, `amphp/http-server`, `thesis/amqp`, `aws/aws-sdk-php`, …), install them directly in your project's root `composer.json`:

```bash
composer require amphp/http-client
phpurs --main Main
php output/Main/main.mod.php
```

Generated entrypoints automatically load `vendor/autoload.php` relative to `--output` when present (or the explicit path passed to `--autoload-path`).

## From legacy `$exports[...]` PHP FFI to idiomatic PHP

Legacy `$exports[...]` fragments remain **100% supported**, so you can migrate incrementally one file at a time:

| Before (legacy `$exports`) | After (idiomatic PHP 8) |
| --- | --- |
| `$exports['add'] = static fn($a) => static fn($b) => $a + $b;` | `function add(int $a, int $b): int { return $a + $b; }` |
| `$exports['log'] = static fn($s) => static function () use ($s) { echo $s; };` | `function log(string $s): void { echo $s; }` |
| Manual `$runAsync` / `$onError` / `$onSuccess` / canceler closures | Ordinary PHP function returning a value or throwing `\Throwable` (optional `Amp\Cancellation $cancel` as 1st param) |
| Manual `(object) ['a' => 1, 'b' => (object) [...]]` casts | Plain PHP associative arrays `['a' => 1, 'b' => [...]]` (converted recursively by `phpurs_record`) |
| `$exports['empty'] = [];` | `#[\PhpursExport('empty')] const EMPTY_MAP = [];` |
| Inline helper closures `use ($helper)` | Ordinary PHP helper functions and `use` imports in a valid `namespace` with `declare(strict_types=1);` |

Once converted, every `.php` FFI file is valid standalone PHP 8 that can be linted with `php -l`, analyzed with PHPStan/Psalm, and unit-tested directly without any `$exports` test harness.
