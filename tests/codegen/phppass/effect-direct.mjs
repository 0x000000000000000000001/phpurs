// Regression tests for PhpPass.EffectDirect (direct __phpurs_eff companions,
// dead private wrapper elimination, small-leaf inlining with alpha-renaming,
// external lazy thunk preservation) and mutual-group nested-branch Effect TCO.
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
  add,
  subInt,
  mulInt,
  lt,
  lte,
  eqInt,
  render,
  runPhp,
  runPhpWithStubs,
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

  const runEff = sliceFn('majDemo_runmajAll__phpurs_eff');
  assert.match(
    runEff,
    /majDemo_summajTwice__phpurs_eff\(/,
    'runAll__phpurs_eff invokes sumTwice__phpurs_eff directly',
  );
  assert.doesNotMatch(
    runEff,
    /phpurs_execute_effect/,
    'runAll__phpurs_eff eliminates phpurs_execute_effect on direct call',
  );
  const runSec = sliceFn('majDemo_runmajAll__phpurs_exact');
  assert.match(
    runSec,
    /majDemo_runmajAll__phpurs_eff\(/,
    'runAll__phpurs_exact delegates to runAll__phpurs_eff',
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

test('EffectDirect + StArrayHoist.Fold: preserves outer-live branch-slot writes for STArray.peek and literal arms', () => {
  // Helper 1 (purs-cmark pattern): STArray.peek with FlaggedMaybe branch writing
  // an outer-live branch slot (`$__ed_0___tN = $__ed_0___st_v_1`) in the Just arm.
  const getNode = new Tuple(
    'getNode',
    abs(
      [0, 1],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('m'),
          2,
          new S.UncurriedEffectApp(v('peekImpl', 'Data.Array.ST'), [
            v('Just', 'Data.Maybe'),
            v('Nothing', 'Data.Maybe'),
            loc(1),
            new S.Accessor(loc(0), new S.GetProp('nodes')),
          ]),
          new S.Branch(
            [
              new S.Pair(
                new S.PrimOp(
                  new S.Op1(
                    new S.OpIsTag(new T.Qualified(new Just('Data.Maybe'), 'Just')),
                    loc(2, 'm'),
                  ),
                ),
                new S.EffectPure(
                  new S.Accessor(
                    loc(2, 'm'),
                    new S.GetCtorField(
                      new T.Qualified(new Just('Data.Maybe'), 'Just'),
                      T.SumType.value,
                      'Maybe',
                      'Just',
                      'value0',
                      0,
                    ),
                  ),
                ),
              ),
              new S.Pair(
                new S.PrimOp(
                  new S.Op1(
                    new S.OpIsTag(new T.Qualified(new Just('Data.Maybe'), 'Nothing')),
                    loc(2, 'm'),
                  ),
                ),
                new S.EffectPure(
                  new S.Lit(
                    new T.LitRecord([
                      new T.Prop('x', lit(-1)),
                      new T.Prop('next', lit(-1)),
                      new T.Prop('tag', new S.Lit(new T.LitString('none'))),
                    ]),
                  ),
                ),
              ),
            ],
            new S.Fail('Failed pattern match'),
          ),
        ),
      ),
    ),
  );

  // TCO worker inlining getNode (Record + String payload).
  const walkNodes = new Tuple(
    'walkNodes',
    abs(
      [0, 1, 2],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('n'),
          3,
          app(v('getNode'), [loc(0), loc(1)]),
          new S.Branch(
            [
              new S.Pair(
                eqInt(new S.Accessor(loc(3, 'n'), new S.GetProp('next')), lit(-1)),
                new S.EffectPure(add(loc(2), new S.Accessor(loc(3, 'n'), new S.GetProp('x')))),
              ),
            ],
            app(v('walkNodes'), [
              loc(0),
              new S.Accessor(loc(3, 'n'), new S.GetProp('next')),
              add(loc(2), new S.Accessor(loc(3, 'n'), new S.GetProp('x'))),
            ]),
          ),
        ),
      ),
    ),
  );

  // Helper 2 (purs-deflate pattern): non-tail branch assigning scalar literals
  // (Int, Number, String, Boolean) into `$__ed_*___tN` slots before goto.
  const writeFlag = new Tuple(
    'writeFlag',
    abs(
      [0, 1, 2],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('r'),
          3,
          new S.UncurriedEffectApp(v('pushImpl', 'Data.Array.ST'), [
            new S.Branch([new S.Pair(loc(1), lit(1))], lit(0)),
            loc(0),
          ]),
          new S.EffectBind(
            new Just('s'),
            4,
            new S.UncurriedEffectApp(v('pushImpl', 'Data.Array.ST'), [
              new S.Branch(
                [new S.Pair(loc(1), new S.Lit(new T.LitString('yes')))],
                new S.Lit(new T.LitString('no')),
              ),
              loc(0),
            ]),
            new S.EffectBind(
              new Just('f'),
              5,
              new S.UncurriedEffectApp(v('pushImpl', 'Data.Array.ST'), [
                new S.Branch(
                  [new S.Pair(loc(1), new S.Lit(new T.LitNumber(1.5)))],
                  new S.Lit(new T.LitNumber(-0.5)),
                ),
                loc(0),
              ]),
              new S.EffectPure(loc(2)),
            ),
          ),
        ),
      ),
    ),
  );

  // Caller inlining writeFlag in both `if` branch and fallthrough with constant true and dynamic flag.
  const writeAll = new Tuple(
    'writeAll',
    abs(
      [0, 1, 2],
      new S.EffectDefer(
        new S.Branch(
          [
            new S.Pair(
              eqInt(loc(2), lit(0)),
              app(v('writeFlag'), [loc(0), new S.Lit(new T.LitBoolean(true)), lit(10)]),
            ),
          ],
          app(v('writeFlag'), [loc(0), loc(1), loc(2)]),
        ),
      ),
    ),
  );

  const php = render([
    { recursive: false, bindings: [getNode] },
    { recursive: true, bindings: [walkNodes] },
    { recursive: false, bindings: [writeFlag] },
    { recursive: false, bindings: [writeAll] },
  ]);

  runPhp(
    php,
    `
$nodes = (object)['value' => [
  (object)['x' => 10, 'next' => 1, 'tag' => 'a'],
  (object)['x' => 32, 'next' => -1, 'tag' => 'b'],
]];
$w = (\\Demo\\majDemo_walkmajNodes((object)['nodes' => $nodes], 0, 0))();
if ($w !== 42) throw new \\Exception('walkNodes=' . var_export($w, true));
$miss = (\\Demo\\majDemo_walkmajNodes((object)['nodes' => $nodes], 99, 5))();
if ($miss !== 4) throw new \\Exception('walkNodes miss=' . var_export($miss, true));

$logA = (object)['value' => []];
$ra = (\\Demo\\majDemo_writemajAll($logA, false, 0))();
if ($ra !== 10 || $logA->value !== [1, 'yes', 1.5]) {
  throw new \\Exception('writeAll const true: ' . json_encode([$ra, $logA->value]));
}
$logB = (object)['value' => []];
$rb = (\\Demo\\majDemo_writemajAll($logB, true, 7))();
if ($rb !== 7 || $logB->value !== [1, 'yes', 1.5]) {
  throw new \\Exception('writeAll dyn true: ' . json_encode([$rb, $logB->value]));
}
$logC = (object)['value' => []];
$rc = (\\Demo\\majDemo_writemajAll($logC, false, 7))();
if ($rc !== 7 || $logC->value !== [0, 'no', -0.5]) {
  throw new \\Exception('writeAll dyn false: ' . json_encode([$rc, $logC->value]));
}
`,
  );
});

test('EffectDirect: multi-return ADT/match unwrap, prologue timing, and cross-module __phpurs_eff call', () => {
  // Multi-return function with ADT switch, nested Int match, and Fail default arm.
  const dispatchEff = new Tuple(
    'dispatchEff',
    abs(
      [0, 1],
      new S.Branch(
        [
          new S.Pair(
            new S.PrimOp(
              new S.Op1(new S.OpIsTag(new T.Qualified(new Just('Data.Maybe'), 'Nothing')), loc(1)),
            ),
            new S.EffectDefer(
              new S.EffectBind(
                new Just('_'),
                2,
                new S.UncurriedEffectApp(v('pushImpl', 'Data.Array.ST'), [
                  new S.Lit(new T.LitString('none')),
                  loc(0),
                ]),
                new S.EffectPure(lit(0)),
              ),
            ),
          ),
          new S.Pair(
            new S.PrimOp(
              new S.Op1(new S.OpIsTag(new T.Qualified(new Just('Data.Maybe'), 'Just')), loc(1)),
            ),
            new S.Branch(
              [
                new S.Pair(
                  eqInt(
                    new S.Accessor(
                      loc(1),
                      new S.GetCtorField(
                        new T.Qualified(new Just('Data.Maybe'), 'Just'),
                        T.SumType.value,
                        'Maybe',
                        'Just',
                        'value0',
                        0,
                      ),
                    ),
                    lit(0),
                  ),
                  new S.EffectDefer(
                    new S.EffectBind(
                      new Just('_'),
                      3,
                      new S.UncurriedEffectApp(v('pushImpl', 'Data.Array.ST'), [
                        new S.Lit(new T.LitString('zero')),
                        loc(0),
                      ]),
                      new S.EffectPure(lit(1)),
                    ),
                  ),
                ),
              ],
              new S.EffectDefer(
                new S.EffectBind(
                  new Just('_'),
                  4,
                  new S.UncurriedEffectApp(v('pushImpl', 'Data.Array.ST'), [
                    new S.Lit(new T.LitString('other')),
                    loc(0),
                  ]),
                  new S.EffectPure(lit(2)),
                ),
              ),
            ),
          ),
        ],
        new S.Fail('Failed pattern match'),
      ),
    ),
  );

  const callDispatch = new Tuple(
    'callDispatch',
    abs([0, 1], new S.EffectDefer(app(v('dispatchEff'), [loc(0), loc(1)]))),
  );

  const php = render([
    { recursive: false, bindings: [dispatchEff] },
    { recursive: false, bindings: [callDispatch] },
  ]);

  assert.match(
    php,
    /function majDemo_dispatchmajEff__phpurs_eff\(/,
    'multi-return ADT/match Effect function exports __phpurs_eff companion',
  );
  const callStart = php.indexOf('function majDemo_callmajDispatch__phpurs_eff(');
  const callSec = php.slice(callStart, php.indexOf('\n}\n', callStart) + 2);
  assert.match(
    callSec,
    /majDemo_dispatchmajEff__phpurs_eff\(/,
    'caller invokes multi-return __phpurs_eff directly',
  );
  assert.doesNotMatch(callSec, /phpurs_execute_effect/, 'zero phpurs_execute_effect in caller');

  runPhpWithStubs(
    php,
    `
$buf = (object)['value' => []];
$r0 = (\\Demo\\majDemo_callmajDispatch($buf, \\Data\\Maybe\\Data_Maybe_Nothing::$instance))();
$r1 = (\\Demo\\majDemo_callmajDispatch($buf, new \\Data\\Maybe\\Data_Maybe_Just(0)))();
$r2 = (\\Demo\\majDemo_callmajDispatch($buf, new \\Data\\Maybe\\Data_Maybe_Just(7)))();
if ([$r0, $r1, $r2] !== [0, 1, 2] || $buf->value !== ['none', 'zero', 'other']) {
  throw new \\Exception('multi-return dispatch: ' . json_encode([$r0, $r1, $r2, $buf->value]));
}
`,
  );
});
