// Regression tests for the TcoRecordOpt PHP pass: unique-ownership single-clone
// and cross-field swap staging inside TCO loops while preserving caller immutability.
import test from 'node:test';
import {
  S,
  T,
  Tuple,
  v,
  loc,
  lit,
  app,
  abs,
  prop,
  add,
  subInt,
  lte,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('TcoRecordOpt: swap staging preserves caller record immutability', () => {
  // TCO loop swapping record fields via record update (tests unique-ownership
  // single-clone + RHS staging).
  const swapLoop = new Tuple(
    'swapLoop',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lte(loc(0), lit(0)), add(prop(loc(1), 'a'), prop(loc(1), 'b')))],
        app(v('swapLoop'), [
          subInt(loc(0), lit(1)),
          new S.Update(loc(1), [
            new T.Prop('a', prop(loc(1), 'b')),
            new T.Prop('b', add(prop(loc(1), 'a'), lit(1))),
          ]),
        ]),
      ),
    ),
  );

  const php = render([{ recursive: true, bindings: [swapLoop] }]);

  runPhpWithStubs(
    php,
    `
$orig = (object)['a' => 10, 'b' => 20];
$res = \\Demo\\majDemo_swapmajLoop(5, $orig);
// Step0:(10,20) -> 1:(20,11) -> 2:(11,21) -> 3:(21,12) -> 4:(12,22) -> 5:(22,13) => 35
if ($res !== 35) throw new \\Exception('swapLoop result: ' . $res);
if ($orig->a !== 10 || $orig->b !== 20) throw new \\Exception('swapLoop mutated caller object');
`,
  );
});
