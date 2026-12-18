# Golden PHP Corpus

Each case in `cases/` renders a fixed input into one or more PHP files.
`expected/` stores the committed reference output so any codegen variation
surfaces as a reviewable diff.

```sh
npm run test:golden     # compare (fails if a single byte changes)
npm run golden:update   # rewrite expected/ after an intentional change
```

A golden case is an ESM module exporting:

- `name`: directory name under `expected/`;
- `render()`: pure function returning `{ '<file>': '<contents>' }`.

Cases import the compiled backend from `output/`: run `npm run build` before
`npm run test:golden` on a fresh checkout. The corpus depends on neither PHP,
external PureScript tools, nor Spago; it compares only the generator output.

Rules:

- Update `expected/` in the same PR as any intentional output change and review
  the resulting diff.
- Add a new case when introducing a stable output family (ADT, TCO, records,
  FFI, runtime, entrypoints, bundle). Do not duplicate behavioral contracts
  already proven by `tests/codegen/`: golden tests freeze output shape, while
  codegen tests verify semantics.
- Never normalize output (no trimming, no path rewriting): the check is strict
  byte-for-byte equality.
