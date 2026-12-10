// Regression tests for the TcoRecordOpt PHP pass: unique-ownership single-clone
// and cross-field swap staging inside TCO loops while preserving caller immutability.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  T,
  Just,
  Tuple,
  v,
  loc,
  lit,
  app,
  abs,
  rec,
  prop,
  ctor,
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

test('TcoRecordOpt.EffectLoop: scalarizes non-escaping tailRecM record state with swap staging', () => {
  const monadRecEff = v('monadRecEffect', 'Control.Monad.Rec.Class');
  const tailRecM = v('tailRecM', 'Control.Monad.Rec.Class');
  const stepFn = abs(
    [1],
    new S.EffectDefer(
      new S.Branch(
        [
          new S.Pair(
            lte(prop(loc(1), 'n'), lit(0)),
            new S.EffectPure(
              ctor('Done', 'Control.Monad.Rec.Class', [add(prop(loc(1), 'a'), prop(loc(1), 'b'))]),
            ),
          ),
        ],
        new S.EffectPure(
          ctor('Loop', 'Control.Monad.Rec.Class', [
            rec([
              ['n', subInt(prop(loc(1), 'n'), lit(1))],
              ['a', prop(loc(1), 'b')],
              ['b', add(prop(loc(1), 'a'), lit(1))],
            ]),
          ]),
        ),
      ),
    ),
  );
  const effSwapLoop = new Tuple(
    'effSwapLoop',
    abs(
      [0],
      new S.EffectDefer(
        app(tailRecM, [
          monadRecEff,
          stepFn,
          rec([
            ['n', loc(0)],
            ['a', lit(10)],
            ['b', lit(20)],
          ]),
        ]),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [effSwapLoop] }]);
  const effSec = php.slice(php.indexOf('// Demo_effSwapLoop'));
  assert.match(effSec, /tco_eff_loop_/, 'tailRecM lowered to tco_eff_loop_');
  assert.match(effSec, /\$__el_/, 'TcoRecordOpt.EffectLoop scalarized flat record state');
  assert.doesNotMatch(
    effSec.slice(effSec.indexOf('tco_eff_loop_')),
    /\(object\)\[/,
    'zero object allocations inside scalarized tco_eff_loop_',
  );

  runPhpWithStubs(
    php,
    `
$fn = \\Demo\\majDemo_effmajSwapmajLoop(5);
if ($fn() !== 35) throw new \\Exception('effSwapLoop result: ' . $fn());
`,
  );
});
