# Conventions

Rules enforced by the compiler, formatters, and `npm run check` across `src/`,
`tests/`, `tools/`, and `docs/`.

## Verification commands

```sh
npm run check             # format, conventions, source-map, docs, shell, build, golden, codegen
npm run check:conventions # headers, size limits, layer imports, raw sentinels, budgets
npm run check:docs        # links, anchors, English consistency, version sync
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
- **Module headers:** every `.purs` module starts with a `-- |` header stating
  its responsibility (and invariant when it owns proofs or budgets).
- **Size limits:** modules stay at or below **400 lines** and top-level
  declarations at or below **60 lines**.
- **Zero-debt baseline:** [`tools/check/conventions-baseline.json`](../tools/check/conventions-baseline.json)
  currently carries **zero accepted exceptions** (`modules: {}`, `functions: {}`,
  `headers: []`, `rawSentinel: {}`). Do not introduce new size or header debt;
  split helpers into cohesive submodules instead.

## Architectural layer boundaries

`src/Phpurs/` is partitioned into two core leaf modules (`Phpurs.Budget`,
`Phpurs.RuntimeNames`) and eight domain layers (`PhpAst`, `Frontend`, `Foreign`,
`TastPass`, `CodeGen`, `PhpPass`, `Printer`, `Build`), orchestrated by `Main` /
`Main.*`.

[`tools/check/conventions-rules.mjs`](../tools/check/conventions-rules.mjs)
enforces these import boundaries statically:

| Layer / module | Allowed internal imports | Forbidden imports |
| --- | --- | --- |
| `Phpurs.Budget`, `Phpurs.RuntimeNames` | Pure leaf modules available to every layer | `Main.*` |
| `Phpurs.PhpAst.*` | `Phpurs.PhpAst.*` only | All higher layers |
| `Phpurs.Frontend.*` | `Phpurs.Frontend.*` only | All other `Phpurs.*` layers |
| `Phpurs.TastPass.Common.*` | `Phpurs.TastPass.Common.*` only | Pass implementations and higher layers |
| `Phpurs.TastPass.*` | `TastPass.*`, `Foreign.*`, `PhpAst.*`, `CodeGen.Types` / `Pipeline`, `Budget` | `CodeGen.{Expr,Declarations,Bindings,Context,Tco,Effects,Intrinsics,Loops}`, `Frontend.*`, `Build.*` |
| `Phpurs.CodeGen.*` | `CodeGen.*`, `TastPass.*`, `PhpPass.*`, `Foreign.*`, `PhpAst.*`, leaves | `Printer.*`, `Frontend.*`, `Build.*` |
| `Phpurs.PhpPass.ArrayRefs.*` | `PhpPass.ArrayRefs.*`, `PhpAst.*` only | Other passes and layers |
| `Phpurs.PhpPass.*` | `PhpPass.*`, `PhpAst.*`, `Printer.*` helpers | `CodeGen.*`, `TastPass.*`, `Frontend.*`, `Build.*` |
| `Phpurs.Printer.*` | `Printer.*`, `PhpAst.*`, `Phpurs.RuntimeNames` | `CodeGen.*`, `TastPass.*`, `PhpPass.*`, `Frontend.*`, `Build.*` |
| Any `Phpurs.*` module | Lower/peer compiler layers per rules above | `Main`, `Main.*` |
| `Main.{Selection,Options,Prepare}` | `Phpurs.*` layers | Other `Main.*` modules |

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
  traversal guards/`foreach` template, nullary singleton `::$instance` accesses,
  and the generated pattern-match failure statement). Any new use needs a comment
  and a test.
- Distinguish `PhpDirectCall` (generated module global via `$GLOBALS`) from
  `PhpNamedCall` (literal PHP function name / runtime helper).
- Adding a `PhpExpr` constructor requires updating both matches in
  `Phpurs.PhpAst.Traversal` and adding a sample in
  `tests/codegen/direct/ast-traversal.mjs`.

## Budgets

- Every numeric safety valve lives in [`src/Phpurs/Budget.purs`](../src/Phpurs/Budget.purs).
  `check:conventions` rejects integer literals `>= 64` outside `Budget.purs`
  (except the CLI default in `src/Phpurs/Build/RewriteLimit.purs`).
- Moving a budget must preserve its value. Changing a threshold requires a
  boundary test and, if output changes, a decision record in `docs/decisions/`.

## Tests

- Test families under `tests/codegen/`: `direct/` (AST, passes, lowerings),
  `cli/` (driver, cache, emission), `ffi/` (foreign adaptation and runtime), plus
  `tests/golden/` (byte-for-byte printed PHP).
- Failure messages must name the fixture and contract under test.
- Golden updates (`npm run golden:update`) must be intentional, reviewed, and
  committed in the same PR as the code change.
- Temporary directories must use `temporaryRoot` or `t.after`; tests never depend
  on machine-local paths or external application trees.

## Documentation and hygiene

- `README.md`, `CONTRIBUTING.md`, `tools/README.md`, and `docs/` are written in
  English; historical reports under `audit/` remain in their original French.
- Every maintained guide is linked from [`docs/index.md`](index.md) or its topic
  index, and every link and heading anchor must resolve (`npm run check:docs`).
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
