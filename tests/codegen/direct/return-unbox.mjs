// Regression tests for the ReturnUnbox PHP pass: unboxing recursive product
// workers with CAF base cases while preserving boxed escaping callers.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Just,
  Tuple,
  int,
  any,
  v,
  loc,
  lit,
  app,
  abs,
  ctor,
  productCtor,
  productField,
  add,
  subInt,
  lt,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('ReturnUnbox: unboxes recursive product worker with CAF leaf and preserves escaping fallback', () => {
  // Recursive 3-field product worker with a constant base case (Nothing, 0, 0)
  // that HoistCafs turns into a static CAF before ReturnUnbox runs.
  const splitWork = new Tuple(
    'splitWork',
    abs(
      [0],
      new S.Branch(
        [
          new S.Pair(
            lt(loc(0), lit(1)),
            productCtor('Trip', 'Demo', [ctor('Nothing', 'Data.Maybe', []), lit(0), lit(0)]),
          ),
        ],
        new S.Let(
          new Just('sub'),
          1,
          app(v('splitWork'), [subInt(loc(0), lit(1))]),
          productCtor('Trip', 'Demo', [
            ctor('Just', 'Data.Maybe', [loc(0)]),
            add(productField(loc(1, 'sub'), 'Trip', 1), loc(0)),
            add(productField(loc(1, 'sub'), 'Trip', 2), lit(1)),
          ]),
        ),
      ),
    ),
  );
  // Non-escaping caller -> should call splitWork__phpurs_unboxed.
  const sumSplit = new Tuple(
    'sumSplit',
    abs(
      [0],
      new S.Let(
        new Just('t'),
        1,
        app(v('splitWork'), [loc(0)]),
        add(productField(loc(1, 't'), 'Trip', 1), productField(loc(1, 't'), 'Trip', 2)),
      ),
    ),
  );
  // Escaping caller -> must keep boxed original splitWork.
  const rawSplit = new Tuple('rawSplit', abs([0], app(v('splitWork'), [loc(0)])));

  const php = render(
    [
      { recursive: true, bindings: [splitWork] },
      { recursive: false, bindings: [sumSplit, rawSplit] },
    ],
    {
      dataDecls: [
        {
          name: 'Trip',
          vars: [],
          constructors: [{ name: 'Trip', fields: [any, int, int] }],
        },
      ],
    },
  );

  assert.match(php, /splitmajWork__phpurs_unboxed/, 'ReturnUnbox creates unboxed product sibling');

  runPhpWithStubs(
    php,
    `
// Run twice to verify CAF base-case stripping never corrupts repeated calls.
if (\\Demo\\majDemo_summajSplit(0) !== 0 || \\Demo\\majDemo_summajSplit(0) !== 0) throw new \\Exception('sumSplit(0)');
if (\\Demo\\majDemo_summajSplit(5) !== 20 || \\Demo\\majDemo_summajSplit(5) !== 20) throw new \\Exception('sumSplit(5)');
$boxed = \\Demo\\majDemo_rawmajSplit(4);
if (!($boxed instanceof \\Demo\\Demo_Trip) || $boxed->value1 !== 10 || $boxed->value2 !== 4) {
  throw new \\Exception('rawSplit escaping fallback');
}
`,
  );
});
