// Regression tests for the LetRecLift TAST pass: lifting mutual local LetRec
// groups and local UncurriedAbs LetRec workers into private module functions.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Just,
  Tuple,
  loc,
  lit,
  app,
  uapp,
  abs,
  add,
  subInt,
  lt,
  lte,
  render,
  runPhp,
} from '../fixtures/tast-builders.mjs';

test('LetRecLift: mutual local LetRec lifts to private module workers', () => {
  const mutualEvenOdd = new Tuple(
    'mutualEvenOdd',
    abs(
      [0],
      new S.LetRec(
        1,
        [
          new Tuple(
            'isEv',
            abs(
              [2],
              new S.Branch(
                [new S.Pair(lte(loc(2), lit(0)), lit(1))],
                app(loc(1, 'isOd'), [subInt(loc(2), lit(1))]),
              ),
            ),
          ),
          new Tuple(
            'isOd',
            abs(
              [3],
              new S.Branch(
                [new S.Pair(lte(loc(3), lit(0)), lit(0))],
                app(loc(1, 'isEv'), [subInt(loc(3), lit(1))]),
              ),
            ),
          ),
        ],
        app(loc(1, 'isEv'), [loc(0)]),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [mutualEvenOdd] }]);
  assert.match(php, /__phpurs_lift_/, 'mutual local LetRec lifted to private module workers');

  runPhp(
    php,
    `
if (\\Demo\\majDemo_mutualmajEvenmajOdd(10) !== 1 || \\Demo\\majDemo_mutualmajEvenmajOdd(11) !== 0) {
  throw new \\Exception('mutualEvenOdd');
}
`,
  );
});

test('LetRecLift: local UncurriedAbs LetRec lifts to top-level worker', () => {
  const uncurriedLift = new Tuple(
    'uncurriedLift',
    abs(
      [0],
      new S.LetRec(
        1,
        [
          new Tuple(
            'go',
            new S.UncurriedAbs(
              [new Tuple(new Just('n'), 2), new Tuple(new Just('acc'), 3)],
              new S.Branch(
                [new S.Pair(lt(loc(2, 'n'), lit(1)), loc(3, 'acc'))],
                uapp(loc(1, 'go'), [subInt(loc(2, 'n'), lit(1)), add(loc(3, 'acc'), loc(2, 'n'))]),
              ),
            ),
          ),
        ],
        uapp(loc(1, 'go'), [loc(0), lit(0)]),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [uncurriedLift] }]);
  assert.match(php, /___phpurs_lift_.*_go/, 'UncurriedAbs LetRec lifted to top-level worker');

  runPhp(
    php,
    `
if (\\Demo\\majDemo_uncurriedmajLift(10) !== 55) throw new \\Exception('uncurriedLift');
`,
  );
});
