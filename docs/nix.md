# Nix installation and development

> [!NOTE]
> **Nix is optional for application developers.** The standalone `phpurs`
> native binary embeds the `mu` PureScript frontend and PBO optimizer; see the
> [Quickstart](quickstart.md) to install it in one command with only PHP 8.4+
> required. Use this flake when you want a reproducible Nix build or development
> shell for compiler work and CI parity.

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
upstream `purs 0.15.16` binary from `purescript-overlay`, wraps it with Nix's
`nodejs-slim`, and passes a SHA-256 toolchain fingerprint to `mainWithToolchain`
so the persistent module cache works out of the box. At runtime, `phpurs`
compiles PureScript applications directly through its embedded `mu` frontend,
with no external GHC build or `purs` fork required.

## Development shell

```bash
nix develop
```

The development shell provides upstream `purs 0.15.16` (for building the JS
compiler host and running `purescript-language-server`), Spago, `purs-tidy`,
`purescript-language-server`, `esbuild`, Node.js, PHP, Composer, and
`nixpkgs-fmt`.

## Checks

```bash
nix flake check -L
```

`nix flake check` evaluates all flake outputs, builds the `phpurs` package, and
runs `checks.<system>.smoke` (`--version`, `--help`, and missing CoreFn error
handling).
