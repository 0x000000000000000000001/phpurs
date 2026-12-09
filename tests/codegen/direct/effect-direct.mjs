// Regression tests for PhpPass.EffectDirect (direct __phpurs_eff companions,
// dead private wrapper elimination, small-leaf inlining with alpha-renaming,
// external lazy thunk preservation) and mutual-group nested-branch Effect TCO.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Just,
  Tuple,
  v,
  loc,
  lit,
  app,
  abs,
  add,
  subInt,
  mulInt,
  lt,
  lte,
  eqInt,
  render,
  runPhp,
} from '../fixtures/tast-builders.mjs';

test('EffectDirect: direct companion, leaf inlining, lazy public contract, and mutual Effect TCO', () => {
  // Small leaf public Effect helper with a branch (tests label + local alpha-renaming
  // across multiple inline sites, plus external lazy thunk semantics).
  const leafBump = new Tuple(
    'leafBump',
    abs(
      [0, 1],
      new S.EffectDefer(
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(0)), new S.EffectPure(lit(0)))],
          new S.EffectPure(add(loc(0), loc(1))),
        ),
      ),
    ),
  );

  // Larger recursive Effect worker calling leafBump twice (tests leaf inlining
  // at two sites with distinct labels/vars and caller aliasing `$x = leaf($x)`).
  const sumTwice = new Tuple(
    'sumTwice',
    abs(
      [0, 1],
      new S.EffectDefer(
        new S.Branch(
          [new S.Pair(lte(loc(0), lit(0)), new S.EffectPure(loc(1)))],
          new S.EffectBind(
            new Just('a'),
            2,
            app(v('leafBump'), [loc(0), lit(1)]),
            new S.EffectBind(
              new Just('b'),
              3,
              app(v('leafBump'), [loc(2, 'a'), loc(1)]),
              app(v('sumTwice'), [subInt(loc(0), lit(1)), loc(3, 'b')]),
            ),
          ),
        ),
      ),
    ),
  );

  // Entrypoint calling sumTwice directly (tests direct call to non-leaf __phpurs_eff
  // companion without closure allocation or \phpurs_execute_effect).
  const runAll = new Tuple(
    'runAll',
    abs(
      [0],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('r'),
          1,
          app(v('sumTwice'), [loc(0), lit(0)]),
          new S.EffectPure(mulInt(loc(1, 'r'), lit(2))),
        ),
      ),
    ),
  );

  // Mutual recursive Effect group where member A has nested pure-condition
  // branches mixing EffectPure, direct self-call, and EffectBind -> mutual B.
  const mutA = new Tuple(
    'mutA',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lte(loc(0), lit(0)), new S.EffectDefer(new S.EffectPure(loc(1))))],
        new S.Let(
          new Just('step'),
          2,
          subInt(loc(0), lit(1)),
          new S.Branch(
            [
              new S.Pair(
                eqInt(loc(2, 'step'), lit(1)),
                app(v('mutA'), [loc(2, 'step'), add(loc(1), lit(100))]),
              ),
            ],
            new S.EffectDefer(
              new S.EffectBind(
                new Just('v'),
                3,
                app(v('mutB'), [loc(2, 'step'), add(loc(1), loc(0))]),
                new S.EffectPure(loc(3, 'v')),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  const mutB = new Tuple(
    'mutB',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lte(loc(0), lit(0)), new S.EffectDefer(new S.EffectPure(loc(1))))],
        new S.EffectDefer(
          new S.EffectBind(
            new Just('r'),
            2,
            app(v('mutA'), [subInt(loc(0), lit(1)), add(loc(1), lit(1))]),
            new S.EffectPure(loc(2, 'r')),
          ),
        ),
      ),
    ),
  );

  const php = render([
    { recursive: false, bindings: [leafBump] },
    { recursive: true, bindings: [sumTwice] },
    { recursive: false, bindings: [runAll] },
    { recursive: true, bindings: [mutA, mutB] },
  ]);

  const sliceFn = (fnName) => {
    const start = php.indexOf(`function ${fnName}(`);
    assert.ok(start >= 0, `${fnName} emitted`);
    const end = php.indexOf('\n}\n', start);
    return php.slice(start, end + 2);
  };

  const sumEff = sliceFn('majDemo_summajTwice__phpurs_eff');
  assert.doesNotMatch(
    sumEff,
    /phpurs_execute_effect/,
    'sumTwice__phpurs_eff has zero phpurs_execute_effect calls',
  );
  assert.match(sumEff, /\$__ed_0_/, 'first leafBump call inlined with __ed_0_ prefix');
  assert.match(sumEff, /\$__ed_1_/, 'second leafBump call inlined with __ed_1_ prefix');
  assert.doesNotMatch(
    sumEff,
    /leafmajBump__phpurs_eff/,
    'leafBump calls fully inlined into sumTwice__phpurs_eff',
  );

  const runSec = sliceFn('majDemo_runmajAll__phpurs_exact');
  assert.match(
    runSec,
    /majDemo_summajTwice__phpurs_eff\(/,
    'runAll invokes sumTwice__phpurs_eff directly',
  );
  assert.doesNotMatch(
    runSec,
    /phpurs_execute_effect/,
    'runAll eliminates phpurs_execute_effect on direct call',
  );

  const mutAEff = sliceFn('majDemo_mutmajA__phpurs_eff');
  assert.match(
    mutAEff,
    /tco_loop_Demo_mutA/,
    'mutA inside mutual group gets Effect TCO after nested branch EffectDefer floating',
  );
  assert.match(mutAEff, /majDemo_mutmajB__phpurs_eff\(/, 'mutA calls mutB__phpurs_eff directly');

  runPhp(
    php,
    `
// Public lazy thunk contract: calling leafBump returns a callable thunk.
$thunk = \\Demo\\majDemo_leafmajBump(4, 5);
if (!\\is_callable($thunk) || $thunk() !== 9) throw new \\Exception('leafBump thunk');
$thunkNeg = \\Demo\\majDemo_leafmajBump(-2, 5);
if ($thunkNeg() !== 0) throw new \\Exception('leafBump neg');

// sumTwice(3, 0): i=3 -> acc=4, i=2 -> acc=7, i=1 -> acc=9; runAll(3) = 18.
$r = \\Demo\\majDemo_runmajAll(3);
if ($r() !== 18) throw new \\Exception('runAll');

// mutA(4, 0): step=3 -> mutB(3, 4) -> mutA(2, 5): step=1 -> self-TCO mutA(1, 105): step=0 -> mutB(0, 106) -> 106.
$m = \\Demo\\majDemo_mutmajA(4, 0);
if ($m() !== 106) throw new \\Exception('mutA=' . $m());
`,
  );
});
