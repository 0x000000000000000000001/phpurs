# Publication scope and compatibility policy

This page defines which interfaces, platforms, and toolchains a `phpurs` release
promises to support. For installation, follow the [quickstart](quickstart.md).
For known constraints, read [limitations](limitations.md).

The [quality record](quality.md) records the verification evidence actually
executed. The [release procedure](release.md) defines the gates required before
tagging and publishing a release.

## Release identity

<!-- phpurs:identity:start -->
| Item | Source of truth |
| --- | --- |
| Package | `phpurs` |
| Documentation target | `1.4.1`, the version in this checkout |
| Published release | [Latest GitHub release](https://github.com/0x000000000000000000001/phpurs/releases/latest) |
| npm registry | [Current npm versions](https://www.npmjs.com/package/phpurs?activeTab=versions) |
| Source version | [`package.json`](../package.json) |
| Versioning | [Semantic Versioning 2.0.0](https://semver.org/) |
| Version tag | `v1.4.1` (annotated tag, SHA-256 checksums, GitHub build provenance) |
<!-- phpurs:identity:end -->

Consult the [quality record](quality.md) and the GitHub Release page for the
live qualification status of a published tag.

Starting with `v1.0.0`, `1.x` releases follow Semantic Versioning 2.0.0:

- **Patch releases (`1.x.y`)** fix bugs, improve diagnostics or performance, and
  do not intentionally break any surface listed under *Compatibility commitments*.
- **Minor releases (`1.x.0`)** add backwards-compatible flags, optimizations, or
  diagnostics. Experimental and internal surfaces may still evolve across minor
  releases.
- **Pre-releases (`-rc.N`)** are built and verified through the exact same
  release pipeline and installer path as final releases.

## Compatibility commitments

The following surfaces are stable across `1.x` releases:

- **Command & installer:** the `phpurs` native binary installed via `install.sh`
  (with SHA-256 verification), the optional npm JavaScript host (`bin/phpurs.js`),
  and the Nix flake package (`nix build` / `nix run`).
- **Project scaffolder:** `phpurs init [dir] [--force]`.
- **Documented CLI options:** `--main`, `--output`, `--ffi`, `--dev`,
  `--release`, `--watch`, `--spago`, `--spago-test`, `--spago-package`,
  `--sources`, `--from-corefn`, `--emit-tcorefn`, `--force`, `--bundle`,
  `--bundle-only`, `--autoload-path`, `--strict`, `--censor-codes`,
  `--json-errors`, `--rewrite-limit`, `--purmeta-cache-mib`, `--no-cache`,
  `--profile-build`, `--profile-purmeta`, `--verbose`, `-q`/`--quiet`,
  `-v`/`-V`/`--version`, and `-h`/`--help`.
- **Mutual-exclusion & exit contracts:** `--dev` + `--release`, `--verbose` +
  `--quiet`, and `--watch` + `--from-corefn` exit non-zero with a diagnostic on
  stderr; successful builds exit `0` and failed builds exit `1` with
  `[phpurs] error: ...`.
- **Generated PHP entrypoints:**
  - Modular entrypoint: `output/<Main>/main.mod.php`
  - Single-file bundle (`--bundle` / `--bundle-only`): `output/<Main>/main.bundle.php`
  - Automatic relative `vendor/autoload.php` resolution (and strict fail-fast `--autoload-path` override)
- **Idiomatic PHP 8 FFI contract:** ordinary PHP 8 functions/constants beside
  `.purs` modules (`declare(strict_types=1);`, `namespace`, `use`,
  `#[\PhpursExport('...')]`), automatic pure/lazy `Effect`/`EffectFnAff`
  wrapping, leading `Amp\Cancellation` or `\PhpursCancelToken` injection,
  recursive associative `array → Record` adaptation, and full backwards
  compatibility with legacy `$exports[...]` fragments.
- **Host parity:** for the same inputs and profile, the standalone native Go
  host (`bin/phpurs-native`) and the JavaScript host (`bin/phpurs.js`) emit
  byte-for-byte identical PHP and JSON files.

Improvements to generated PHP code, optimizer passes, diagnostics, and internal
file layout outside the documented entrypoints are permitted in minor and patch
releases.

## Experimental or internal surfaces

The following are not `1.x` compatibility commitments:

- Exact generated PHP symbol names, namespace-local helper naming (`maj*`),
  comment formatting, or non-entrypoint files inside `output/`.
- Internal caches and manifests: `output/.phpurs-cache/`, `.mu-cache/`,
  `.purmeta/`, and `output/.phpurs-outputs.json`.
- `--profile-build` JSON schema and `[phpurs]` timing/diagnostic formatting on
  stderr (human-readable observability, not a stable API).
- The `tcorefn` / TAST schema emitted by `mu` (`--emit-tcorefn`) and consumed by
  `--from-corefn`.
- Optimizer heuristics, rewrite budgets, and benchmark timings.
- The `phpurs-*` library ports are separate repositories pinned in
  [`bootstrap-sources.json`](../bootstrap-sources.json) and versioned
  independently.

## Supported platforms and toolchains

| Target | Native compiler binary | Generated PHP execution | Release status |
| --- | --- | --- | --- |
| `linux/amd64` | Tier 1 | Tier 1 (PHP 8.4, 8.5) | Release-blocking |
| `linux/arm64` | Tier 1 | Tier 1 (PHP 8.4, 8.5) | Release-blocking |
| `darwin/arm64` | Tier 1 | Tier 1 (PHP 8.4, 8.5) | Release-blocking |
| Windows | Not supported | Not supported | Out of scope |
| 32-bit targets | Not supported | Not supported | Out of scope |

Runtime and optional toolchain reference:

| Tool | Required to use standalone `phpurs`? | Supported reference | Notes |
| --- | --- | --- | --- |
| PHP | **Yes** | `8.4+`, `8.5+` (64-bit) | Executes generated PHP; Zend OPcache JIT recommended for production |
| Composer | Only for external PHP SDKs | `2.x` | Optional; pure PureScript projects (including `Aff` and `UUID`) need zero Composer |
| Spago | Only for registry dependencies | `1.x` | `spago fetch` populates `.spago/` and `spago.lock` |
| Node.js | **No** (optional JS host only) | `20+` / `22+` | Needed only for `npm install phpurs` or developing `phpurs` itself |
| `purs` | **No** | - | Embedded `mu` compiles `.purs` directly; upstream `purs` is only for IDE/LSP |
