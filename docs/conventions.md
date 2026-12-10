# Conventions

Rules enforced by the compiler, formatters, and `npm run check` across `src/`,
`tests/`, `tools/`, and `docs/`.

## Verification commands

```sh
npm run check             # format, conventions, source-map, docs, shell, build, golden, codegen
npm run check:conventions # headers, size limits, layer imports, raw sentinels, budgets, FFI parity
npm run check:docs        # links, anchors, English consistency, orphan checks, version sync
npm run check:shell       # bash -n and shellcheck on install.sh, bin/*, tools/*/*.sh
npm run test:golden       # byte-for-byte printed PHP snapshots
npm run check:commit -- "feat(ast): describe the change"
```

Checks fail on the first violation; scripts never mask exit codes (no `| tail`
in npm scripts; shell entry points use `set -euo pipefail`).

## Module shape and zero-debt baseline

- **One concern per module:** file paths mirror module names
  (`Phpurs.CodeGen.Expr` → `src/Phpurs/CodeGen/Expr.purs`), with paired `.js`
  and `.go` host FFI files placed beside their `.purs` wrapper.
- **Host FFI companion parity:** every `src/**/*.js` file must have a sibling
  `src/**/*.go` file (and vice versa), and every host FFI pair must be documented
  in [`docs/ffi-boundaries.md`](ffi-boundaries.md).
- **Module headers:** every `.purs` module starts with a `-- |` header stating
  its responsibility (and invariant when it owns proofs or budgets).
- **Size limits:** modules stay at or below **400 lines** and top-level
  declarations at or below **60 lines**.
- **Zero-debt baseline:** [`tools/check/conventions-baseline.json`](../tools/check/conventions-baseline.json)
  currently carries **zero accepted exceptions** (`modules: {}`, `functions: {}`,
  `headers: []`, `rawSentinel: {}`). Do not introduce new size or header debt;
  split helpers into cohesive submodules instead.

## Architectural layer boundaries

`src/Phpurs/` is partitioned into three core leaf modules (`Phpurs.Budget`,
`Phpurs.Hash`, `Phpurs.RuntimeNames`) and eight domain layers (`PhpAst`,
`Frontend`, `Foreign`, `TastPass`, `CodeGen`, `PhpPass`, `Printer`, `Build`),
orchestrated by `Main` / `Main.*`.

[`tools/check/conventions-rules.mjs`](../tools/check/conventions-rules.mjs)
enforces these import boundaries statically:

| Layer / module | Allowed internal imports | Forbidden imports |
| --- | --- | --- |
| `Phpurs.Budget`, `Phpurs.Hash`, `Phpurs.RuntimeNames` | Pure leaf modules (available to every layer) | Any `Phpurs.*` or `Main.*` module |
| `Phpurs.PhpAst.*` | `Phpurs.PhpAst.*` and core leaves only | All higher layers |
| `Phpurs.Frontend.*` | `Phpurs.Frontend.*` and core leaves only | All other `Phpurs.*` layers |
| `Phpurs.TastPass.Common.*` | `Phpurs.TastPass.Common.*` and core leaves only | Pass implementations and higher layers |
| `Phpurs.TastPass.*` | `TastPass.*`, `Foreign.*`, `PhpAst.*`, `CodeGen.Types` / `Pipeline`, core leaves | `CodeGen.{Expr,Declarations,Bindings,Context,Tco,Effects,Intrinsics,Loops}`, `Frontend.*`, `Build.*` |
| `Phpurs.CodeGen.*` | `CodeGen.*`, `TastPass.*`, `PhpPass.*`, `Foreign.*`, `PhpAst.*`, core leaves | `Printer.*`, `Frontend.*`, `Build.*` |
| `Phpurs.PhpPass.ArrayRefs.*` | `PhpPass.ArrayRefs.*`, `PhpAst.*`, core leaves only | Other passes and layers |
| `Phpurs.PhpPass.*` | `PhpPass.*`, `PhpAst.*`, core leaves only | `Printer.*`, `CodeGen.*`, `TastPass.*`, `Frontend.*`, `Build.*` |
| `Phpurs.Printer.*` | `Printer.*`, `PhpAst.*`, core leaves | `CodeGen.*`, `TastPass.*`, `PhpPass.*`, `Frontend.*`, `Build.*` |
| Any `Phpurs.*` module | Lower/peer compiler layers per rules above | `Main`, `Main.*` |
| `Main.{Init,Selection,Options,Prepare}` | `Phpurs.*` layers | Other `Main.*` modules |

## Naming

- Keep PBO's `module_` field name; do not rename it locally.
- Private generated names use `__phpurs_*` prefixes through
  `Phpurs.TastPass.Protocol.privateName` or
  `Phpurs.TastPass.Common.Names.freshPrefixFor`.
- Generated PHP runtime helper names are declared once in
  `Phpurs.RuntimeNames` and referenced from there.

## PHP AST

- Never use `PhpRaw ""` as a sentinel; unary operators use `PhpUnaryOp`.
- `PhpRaw` is strictly limited to its documented escape hatches (contracted Array
  and ListFusion loop templates/guards, nullary singleton `::$instance` accesses,
  and the generated pattern-match failure statement). Any new use needs a comment
  and a test.
- Distinguish `PhpDirectCall` (generated module global via `$GLOBALS`) from
  `PhpNamedCall` (literal PHP function name / runtime helper).
- Shared CFG, liveness, variable-mention, purity, and single-entry TCO-loop
  analyses live in `Phpurs.PhpAst.Analysis` rather than being duplicated across
  passes.
- Adding a `PhpExpr` constructor requires updating both matches in
  `Phpurs.PhpAst.Traversal`, reviewing `Phpurs.PhpAst.Analysis`, and adding a
  sample in `tests/codegen/printer/ast-traversal.mjs`.

## Budgets

- Every numeric safety valve lives in [`src/Phpurs/Budget.purs`](../src/Phpurs/Budget.purs).
  `check:conventions` rejects integer literals `>= 64` outside `Budget.purs`
  (exempting CLI option bounds in `src/Phpurs/Build/PurmetaBudget.purs` and
  `src/Phpurs/Build/RewriteLimit.purs`).
- Moving a budget must preserve its value. Changing a threshold requires a
  boundary test and, if output changes, a decision record in `docs/decisions/`.

## Tests

- Test families under `tests/codegen/` mirror compiler layers: `tast/` (TAST
  passes), `codegen/` (lowering and intrinsics), `phppass/` (PHP AST passes),
  `printer/` (AST, printer, properties), `cli/` (driver, cache, emission), and
  `ffi/` (foreign adaptation and runtime), plus `tests/golden/` (byte-for-byte
  printed PHP).
- Name test files by pass or compiler domain, never by chronological sprint wave
  (`wave*` filenames are rejected by `check:conventions`).
- Failure messages must name the fixture and contract under test.
- Golden updates (`npm run golden:update`) must be intentional, reviewed, and
  committed in the same PR as the code change.
- Temporary directories must use `temporaryRoot` or `t.after`; tests never depend
  on machine-local paths or external application trees (aside from the explicit
  sibling `phpurs-*` FFI contract suites documented in
  [`tests/codegen/README.md`](../tests/codegen/README.md)).

## Documentation and hygiene

- `README.md`, `CONTRIBUTING.md`, `SECURITY.md`, `tools/README.md`,
  `tests/{codegen,golden,runner}/README.md`, `examples/**/README.md`, and `docs/`
  are written in English; historical reports under `audit/` remain in their
  original French.
- Never use em-dashes (`U+2014`) in maintained code, comments, or documentation;
  use colons, commas, parentheses, or separate sentences instead.
- Every maintained guide under `docs/` is linked from [`docs/index.md`](index.md)
  or its topic index, and every link and heading anchor must resolve
  (`npm run check:docs`).
- Per-pass contracts live in [`docs/compiler/passes.md`](compiler/passes.md);
  architectural decisions live in [`docs/decisions/`](decisions/README.md).
- Keep [`docs/compiler.md`](compiler.md) a concise hub (under 250 lines enforced
  by `check-docs.mjs`; target `<= 150` lines).
- Text files use LF line endings (`.editorconfig`). Never commit `output/`,
  `.purmeta/`, `bin/phpurs.js`, `bin/phpurs-native`, or scratch directories.

## Commits and pull requests

- Commit messages and PR titles follow Conventional Commits:
  `type(scope): summary`, where `type` is one of
  `feat|fix|refactor|docs|test|build|perf|chore` with a lowercase scope.
- Squash merges use the PR title as the commit message.
