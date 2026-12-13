# Release procedure

This document defines the checklist, automated gates, publication steps, and
rollback policy for cutting a `phpurs` release.

## Pre-release qualification checklist

Every release tag (`vX.Y.Z` or `vX.Y.Z-rc.N`) must satisfy **all** of the
following checks on the exact tagged commit:

1. **Version & manifest synchronization**
   - Update `"version"` in [`package.json`](../package.json).
   - Run `node tools/docs/sync-docs.mjs` to synchronize `src/Main/Options.purs`,
     `flake.nix`, `install.sh`, `README.md`, `docs/quality.md`, and
     `docs/publication-scope.md`.
   - Run `npm run check:toolchain` to verify `tools/check/toolchain.json`,
     `bootstrap-sources.json`, and `flake.lock` agree on pinned compiler and
     library revisions.
   - Update [`CHANGELOG.md`](../CHANGELOG.md) with the dated release entry.
2. **Core verification (`npm run check`)**
   - `npm run format:check` (`purs-tidy` + `prettier`)
   - `npm run check:conventions` (0 errors, 0 warnings)
   - `npm run check:source-map` (all compiler modules mapped)
   - `npm run check:docs` (all Markdown links and anchors valid)
   - `node tools/docs/sync-docs.mjs --check`
   - `npm run check:shell` (`bash -n` + `shellcheck -x`)
   - `npm run build` (`spago build` + `bin/phpurs.js` bundle)
   - `npm run test:golden` (13 byte-for-byte PHP snapshots)
   - `npm run test:codegen` (334 tests across 83 suites under PHP 8.4 and PHP 8.5)
3. **Native host & cross-host parity**
   - Build `bin/phpurs-native` using the pinned `gopurs` release from
     `bootstrap-sources.json`.
   - Verify byte-for-byte JS == Native output identity (`tools/check/check-output-identity.mjs hosts`)
     on `examples/hello-world`, `examples/hello-ffi`, and `examples/task-list-api`
     in Release, `--dev`, and `--bundle` modes.
   - Pass `npm run test:smoke` and `node examples/task-list-api/test.mjs` on both
     `bin/phpurs.js` and `bin/phpurs-native`.
4. **Language & ecosystem qualification**
   - Pass all 319 active `tests/passing/` fixtures (`tools/test/run-passing.mjs`) in
     Release modular + bundle + PHP 8.5 JIT and `--dev` modular (4 CI shards).
   - Pass all 11 sibling `phpurs-*` library test suites
     (`tools/test/run-library-tests.mjs --jit`).
   - Pass the 2-layer `altbak.pub` benchmark & compile-time guardrails
     (`tools/test/ci-benchmark-guard.mjs`, 143/143 exact oracles).
   - Pass blocking `nix flake check`, `nix build`, and `nix develop`.

## Cutting a GitHub Release

1. Ensure the target commit on `main` has a **100% green** `check` workflow run
   across all jobs (`check 8.4`, `check 8.5`, `native-build`,
   `passing-fixtures (1..4)`, `library-tests`, `benchmark-guard`, `nix`).
2. Create and push an annotated tag:

   ```bash
   git tag -a vX.Y.Z -m "phpurs vX.Y.Z"
   git push origin vX.Y.Z
   ```

3. Watch `.github/workflows/release.yml` complete across all three Tier-1 targets:
   - `linux-amd64` (`ubuntu-24.04`)
   - `linux-arm64` (`ubuntu-24.04-arm`)
   - `darwin-arm64` (`macos-15`)
   Each target builds its native binary from pinned `gopurs`, runs
   `tools/test/release-smoke.mjs` and `examples/task-list-api/test.mjs` (plus
   `tools/check/check-output-identity.mjs hosts` on `linux-amd64` and
   `darwin-arm64`; `linux-arm64` skips the npm JS-host comparison because npm
   `purescript` does not publish a Linux arm64 binary), generates `SHA256SUMS`,
   signs GitHub build provenance attestations (`actions/attest-build-provenance`),
   and uploads artifacts to the `publish-draft` job, which creates a **draft**
   GitHub Release (`gh release create --draft`).

4. Review the draft GitHub Release assets, checksums, and generated notes, then
   publish the release in GitHub.

5. Verify the live installer end-to-end:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/phpurs/main/install.sh | PHPURS_VERSION=X.Y.Z sh
   phpurs --version
   ```

## Publishing the optional npm package

The npm package (`phpurs`) ships the zero-dependency JavaScript host
(`bin/phpurs.js`) for npm/Spago workspaces. After the GitHub Release succeeds:

```bash
npm run check
npm pack --dry-run   # confirm zero dependencies and clean file list
npm publish          # interactive 2FA auth on npmjs.org
```

For pre-releases (`X.Y.Z-rc.N`), publish with `--tag next` so `latest` stays on
the previous stable release.

## Rollback policy

- **Never delete or force-retag** a published release tag or overwrite an npm
  version.
- If a critical regression is discovered after publication:
  1. Mark the GitHub Release notes with a clear warning banner pointing to the
     last known-good tag (or publish a patch release `vX.Y.(Z+1)` immediately).
  2. On npm, deprecate the affected version (`npm deprecate phpurs@X.Y.Z "..."`)
     and point `dist-tag latest` to the fixed or previous safe release.
  3. Add a regression test (and, if performance-related, a deterministic Layer 1
     sentinel in `tools/test/ci-benchmark-guard.mjs`) before cutting the patch.
