# Nix installation and development

> [!NOTE]
> **Nix is optional for application developers.** The standalone `phpurs`
> native binary embeds the `mu` PureScript frontend and PBO optimizer; see the
> [Quickstart](quickstart.md) to install it in one command with only PHP 8.4+
> required. Use this flake when you want a reproducible Nix development shell
> for compiler work, CI parity, or legacy `--from-corefn` workflows.

The flake exposes packages, executable apps, development shells, and checks for
`x86_64-linux`, `aarch64-linux`, and `aarch64-darwin`. Its inputs are pinned by
`flake.lock`; it does not read sibling checkouts from the host filesystem.

## Install or run the compiler host

Run directly from GitHub:

```bash
nix run github:0x000000000000000000001/phpurs -- --version
```

Or build from a local checkout:

```bash
nix build .#default
./result/bin/phpurs --version
```

The Nix package builds the JavaScript compiler host (`phpurs-backend.cjs`) from
the locked PureScript sources (`spago.lock`, `pbo`, and `mu`) using the prebuilt
`purs 0.15.16` binary from `purescript-overlay` (so `nix run` and `nix build` do
not compile the Haskell `purs-tast` fork), wraps it with Nix's `nodejs-slim`,
and passes a SHA-256 toolchain fingerprint to `mainWithToolchain` so the
persistent module cache works out of the box.

## Development shell

```bash
nix develop
```

The development shell provides the pinned TAST `purs` frontend, Spago,
`purs-backend-es`, `purs-tidy`, `purescript-language-server`, `esbuild`,
Node.js, PHP, Composer, and `nixpkgs-fmt`.

## Typed frontend and Foundation test patch

`nix/purs-tast.nix` builds the TAST PureScript fork (`purs-tast`) with GHC
9.8.4. Its Haskell dependency override applies a test-only patch
(`nix/patches/foundation-divisible-domain.patch`) to `foundation-0.0.30`'s
[division property](https://hackage.haskell.org/package/foundation-0.0.30/src/tests/Test/Foundation/Number.hs).

Under GHC 9.8.4 on Linux, `foundation`'s QuickCheck-style division property
can sample `Int8 (-128) / (-1)` (for example seed `5576833819021412192`), whose
quotient `128` overflows `Int8`. The property already excludes division by
zero; the patch also skips quotients that fail an `Integer` round-trip through
the tested type while keeping the library implementation, test count, and
random seeds unchanged.

## Checks

```bash
nix flake check -L
```

`nix flake check` evaluates all flake outputs, builds the `phpurs` package, and
runs `checks.<system>.smoke` (`--version`, `--help`, and missing CoreFn error
handling).
