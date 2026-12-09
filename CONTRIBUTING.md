# Contributing

This repository builds the PHP backend for PureScript, embedding
[mu](https://github.com/0x000000000000000000001/mu) and
`purescript-backend-optimizer` (and also supporting TAST `corefn.json` via
`--from-corefn`). The conventions are enforced by `npm run check`; the rationale
lives in [`docs/conventions.md`](docs/conventions.md) and
[`docs/decisions/`](docs/decisions/README.md).

## Setup

Requirements for the JavaScript host: Node 20 or newer, npm 10 or newer,
PHP 8.4 or newer, and Composer for application tests. Spago and `purs` come
from the npm dependencies. The native host additionally needs gopurs, its
library checkouts and Go; see [development](docs/development.md).

```sh
git clone git@github.com:0x000000000000000000001/phpurs.git
cd phpurs
./bin/setup             # clone sibling libraries and pinned PBO/mu sources
npm ci                  # install dependencies and build the JavaScript host
npm run check:toolchain # verify both source checkouts and configured paths
npm run check           # formatting, structure, docs, build, golden, codegen tests
```

`tools/check/toolchain.json` pins the shared PBO and mu sources at
`../../purescript-backend-optimizer` and `../../mu`. `./bin/setup` clones
missing checkouts without changing existing ones.

Both compiler hosts can compile applications from source with embedded mu.
Using `--from-corefn`, the language fixture runner or `test:tast-smoke`
requires the TAST-capable `purs` fork to compile the application first. The
smoke test accepts its executable or checkout through `PHPURS_TAST_PURS`;
see [tests](docs/development.md#tests).

## Layout

- `src/Phpurs/` — passes, PHP AST, printer, cache, emission.
- `src/Main.purs` and `src/Main/` — CLI orchestration, inputs, generation and output.
- `src/Phpurs/Frontend/` — mu compilation and application source discovery.
- `tests/codegen/{direct,cli,ffi}/` — AST/pass, driver, and FFI tests.
- `tests/golden/` — byte-for-byte printed PHP.
- `tests/tast/` — integration with the TAST compiler fork.
- `docs/` — contributor documentation; `docs/decisions/` holds ADRs.
- [`tools/`](tools/README.md) — build, check, docs, and test helpers.

## Recipes

**Add a pass.** Create a module exporting `optimize :: BackendModule -> Result`
(use `Phpurs.Pass` for the guard, `scanGroups`, `privateName`, and
`Phpurs.Budget` for every threshold). Add its card to
`docs/compiler/passes.md`, its row in the pass pipeline, a direct test, and a
golden case when the printed output changes.

**Change a budget.** Edit `src/Phpurs/Budget.purs` only; moving a value must not
change it. Changing one needs a boundary test and an ADR when output changes.

**Add a PHP AST form.** Add the constructor, both traversal matches, the printer
case, a sample in `tests/codegen/direct/ast-traversal.mjs`, and update
`docs/compiler.md` when a raw form is replaced.

**Change FFI.** Keep the fragment self-contained, document the `$exports` shape
and calling convention, and update [`docs/ffi-boundaries.md`](docs/ffi-boundaries.md)
(and [`docs/ffi-idiomatic.md`](docs/ffi-idiomatic.md) for idiomatic PHP FFI).

**Change printed output.** Run `npm run golden:update`, review the diff in
`tests/golden/expected/`, and keep the update in the same PR as the code.

**Move or rename a module.** Run `npm run docs:source-map`; `check:source-map`
fails while the page is stale. Update the nearest architecture pointer and
`docs/compiler/passes.md` if a pass moved.

## Pull requests

- Reference the related issue or task when applicable.
- Keep one reviewable change per PR; do not mix a move with an algorithm change.
- PR titles use Conventional Commits (`feat(passes): …`), enforced in CI.
- `npm run check` must be green; a deliberate output change is a reviewed golden
  diff, never a silent one.
- CI runs `check`, the shell static analysis and the PR-title check. Branch
  protection is a repository setting, not a file in this tree.
