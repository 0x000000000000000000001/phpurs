# Contributing

Welcome! This repository builds the PHP 8.4+ compiler backend for PureScript,
embedding [mu](https://github.com/0x000000000000000000001/mu) and
`purescript-backend-optimizer` (PBO), with both a standalone native Go binary
(`bin/phpurs-native`) and a Node.js host (`bin/phpurs.js`).

All structural and quality conventions are checked automatically by
`npm run check`. See [`docs/conventions.md`](docs/conventions.md) for the rules
and [`docs/decisions/`](docs/decisions/README.md) for architectural decisions.

## Setup

**Node.js host prerequisites:** Node 20+, npm 10+, PHP 8.4+, and Composer (for
application tests). Spago and the host `purs` compiler are installed via npm.
**Native Go host prerequisites:** `gopurs`, its Go support libraries, and Go
(see [`docs/development.md`](docs/development.md)).

```sh
git clone https://github.com/0x000000000000000000001/phpurs.git
cd phpurs
./bin/setup             # clone sibling libraries and pinned PBO/mu sources
npm ci                  # install dependencies and build bin/phpurs.js
npm run check:toolchain # verify local PBO/mu checkouts and pinned revisions
npm run check           # format, conventions, source-map, docs, shell, build, golden, codegen
```

`tools/check/toolchain.json` pins the shared PBO and `mu` checkouts at
`../../purescript-backend-optimizer` and `../../mu`. `./bin/setup` clones missing
checkouts without touching existing ones.

Both hosts compile applications directly from PureScript source via embedded
`mu`. Using `--from-corefn`, `./bin/test`, or `npm run test:tast-smoke`
additionally requires the TAST-capable `purs` fork (pass `PHPURS_TAST_PURS` to
locate it; see [tests](docs/development.md#tests)).

## Repository layout

- `src/Main.purs` and `src/Main/`: CLI orchestration, `init` scaffolding,
  options, inputs, selection, preparation, generation, watch mode, and output
  finalization.
- `src/Phpurs/{Budget,Hash,RuntimeNames}.purs`: shared leaf budgets, SHA-256
  content fingerprints, and runtime names.
- `src/Phpurs/{PhpAst,Frontend,Foreign,TastPass,CodeGen,PhpPass,Printer,Build}/`:
  the eight compiler domain layers (see [`docs/compiler/source-map.md`](docs/compiler/source-map.md)).
- `tests/codegen/{tast,codegen,phppass,printer,cli,ffi}/`: six compiler-layer
  test families plus shared `fixtures/`.
- `tests/golden/`: byte-for-byte printed PHP snapshots.
- `tests/passing/`, `tests/runner/`, and `tests/tast/`: PureScript language
  fixtures, pinned passing runner manifest, and TAST fork integration smoke tests.
- `docs/`: user, architecture, and maintainer documentation (`docs/decisions/`
  holds ADRs).
- [`tools/`](tools/README.md): `build/`, `check/`, `docs/`, and `test/` scripts.

## Common recipes

- **Add a TAST pass:** place it under `src/Phpurs/TastPass/`, export a pure
  `optimize` function using `Phpurs.TastPass.Protocol` (`smallModule`,
  `scanGroups`, `privateName`) and `Phpurs.Budget` for all numeric thresholds.
  Wire it into `runTastPipeline` in `src/Phpurs/CodeGen/Pipeline.purs`, add its
  card to [`docs/compiler/passes.md`](docs/compiler/passes.md) and
  [`docs/compiler/pipeline.md`](docs/compiler/pipeline.md), add a regression
  test under `tests/codegen/tast/`, and run `npm run docs:source-map`.
- **Add a PHP AST pass:** place it under `src/Phpurs/PhpPass/`, wire it into
  `runPhpPasses` in `src/Phpurs/PhpPass/Pipeline.purs`, document it in
  [`docs/compiler/passes.md`](docs/compiler/passes.md) and
  [`docs/compiler/pipeline.md`](docs/compiler/pipeline.md), add a regression
  test under `tests/codegen/phppass/`, and run `npm run docs:source-map`.
- **Change a budget:** edit `src/Phpurs/Budget.purs` only. Keep moves
  value-preserving; threshold changes require a boundary test and an ADR when
  output changes.
- **Add a `PhpExpr` form:** update `src/Phpurs/PhpAst.purs`, both matches in
  `src/Phpurs/PhpAst/Traversal.purs`, shared queries in
  `src/Phpurs/PhpAst/Analysis.purs`, the printer in `src/Phpurs/Printer/`,
  `tests/codegen/printer/ast-traversal.mjs`, and
  [`docs/compiler/lowering.md`](docs/compiler/lowering.md).
- **Add or change compiler host FFI:** provide matching `.js` and `.go`
  companions next to the `.purs` module, document the contract in
  [`docs/ffi-boundaries.md`](docs/ffi-boundaries.md), and verify JS == Native
  parity with `node tools/check/check-output-identity.mjs hosts`.
- **Change printed PHP output:** run `npm run golden:update`, review the diff
  under `tests/golden/expected/`, and include it in the same PR.
- **Add, move, or rename a module:** run `npm run docs:source-map` so
  `docs/compiler/source-map.md` stays in sync (`npm run check:source-map`
  enforces this), and respect layer boundaries in
  `tools/check/conventions-rules.mjs` and the zero-debt limits in
  `tools/check/conventions-baseline.json`.

## Pull requests

- Keep one reviewable concern per PR; separate code moves from behavioral or
  algorithmic changes.
- Use Conventional Commits for PR titles and commits (`feat(passes): ...`),
  checked by `npm run check:commit` and CI.
- Ensure `npm run check` passes cleanly (`0` convention violations, `0` doc
  errors/warnings, green goldens and codegen tests).
- Performance claims must follow [`docs/benchmark-protocol.md`](docs/benchmark-protocol.md)
  and be compared against the baselines in `altbak.pub/README.md`.
