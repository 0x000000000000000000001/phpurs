// Regression tests for the HoistCafs PHP pass: static CAF hoisting of closed
// dictionary prefixes in value functions, skipping 0-arg Effect thunks, and
// global CAF slots for closed inner closures.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Tuple,
  Just,
  v,
  loc,
  lit,
  app,
  abs,
  prop,
  add,
  lt,
  render,
  runPhp,
} from '../fixtures/tast-builders.mjs';

test('HoistCafs: hoists closed dictionary prefix in value functions and skips 0-arg Effect thunks', () => {
  const dictCall = new Tuple(
    'dictCall',
    abs(
      [0],
      app(prop(v('traversableDict', 'Demo'), 'traverse'), [
        v('applicativeDict', 'Demo'),
        v('stepFn', 'Demo'),
        loc(0),
      ]),
    ),
  );
  const effectThunk = new Tuple(
    'effectThunk',
    new S.EffectDefer(
      new S.EffectPure(
        app(prop(v('traversableDict', 'Demo'), 'traverse'), [
          v('applicativeDict', 'Demo'),
          v('stepFn', 'Demo'),
          lit(1),
        ]),
      ),
    ),
  );
  const php = render([{ recursive: false, bindings: [dictCall, effectThunk] }]);
  const dictSection = php.slice(
    php.indexOf('// Demo_dictCall'),
    php.indexOf('// Demo_effectThunk'),
  );
  const effSection = php.slice(php.indexOf('// Demo_effectThunk'));
  assert.match(
    dictSection,
    /static \$__phpurs_caf_0 = null;/,
    'value function hoists closed dict specialization',
  );
  assert.doesNotMatch(
    effSection,
    /static \$__phpurs_caf_/,
    '0-arg Effect thunk is never static-hoisted',
  );

  runPhp(
    php,
    `
$initCount = 0;
$GLOBALS['Demo_applicativeDict'] = (object)['tag' => 'app'];
$GLOBALS['Demo_stepFn'] = fn($x) => $x * 2;
$GLOBALS['Demo_traversableDict'] = (object)[
  'traverse' => function($dict) use (&$initCount) {
    ++$initCount;
    return function($f, $x = null) {
      if (\\func_num_args() < 2) return fn($x) => $f($x);
      return $f($x);
    };
  },
];
if (\\Demo\\majDemo_dictmajCall(3) !== 6 || \\Demo\\majDemo_dictmajCall(4) !== 8 || $initCount !== 1) {
  throw new \\Exception("CAF init count=$initCount");
}
($GLOBALS['Demo_effectThunk'])();
($GLOBALS['Demo_effectThunk'])();
if ($initCount !== 3) throw new \\Exception("Effect thunk unexpectedly cached: $initCount");
`,
  );
});

test('HoistCafs: capturing closure with closed inner closure uses global CAF slot', () => {
  // Capturing closure containing a closed inner closure -> must hoist to $GLOBALS CAF slot.
  const makeAdder = new Tuple(
    'makeAdder',
    abs([0], abs([1], add(loc(0), app(abs([2], add(loc(2), lit(1))), [loc(1)])))),
  );

  const php = render([{ recursive: false, bindings: [makeAdder] }]);
  runPhp(
    php,
    `
if (\\Demo\\majDemo_makemajAdder(10, 5) !== 16) throw new \\Exception('makeAdder');
`,
  );
});

test('HoistCafs: propagates immutable CAF locals across chained pure combinators', () => {
  // let d1 = Data.Demo.mkBase(dictA, dictB)  (used twice so Simplify keeps the Let)
  // let d2 = Data.Demo.mkWrap(d1, \y -> Data.Demo.useBase(d1, y))
  // in Data.Demo.run(d2, x)
  const chained = new Tuple(
    'chained',
    abs(
      [0],
      new S.Let(
        new Just('d1'),
        1,
        app(v('mkBase', 'Data.Demo'), [v('dictA', 'Data.Demo'), v('dictB', 'Data.Demo')]),
        new S.Let(
          new Just('d2'),
          2,
          app(v('mkWrap', 'Data.Demo'), [
            loc(1, 'd1'),
            abs([3], app(v('useBase', 'Data.Demo'), [loc(1, 'd1'), loc(3)])),
          ]),
          new S.Branch(
            [new S.Pair(lt(loc(0), lit(0)), app(v('runNeg', 'Data.Demo'), [loc(2, 'd2'), loc(0)]))],
            app(v('runPos', 'Data.Demo'), [loc(2, 'd2'), loc(0)]),
          ),
        ),
      ),
    ),
  );
  const php = render([{ recursive: false, bindings: [chained] }]);
  const sec = php.slice(
    php.indexOf('function majDemo_chained__phpurs_exact'),
    php.indexOf('function majDemo_chained('),
  );
  assert.match(sec, /static \$__phpurs_caf_0 = null;/, 'hoists first CAF in chain');
  assert.match(sec, /static \$__phpurs_caf_1 = null;/, 'hoists dependent CAF via immutable local');

  runPhp(
    php,
    `
$baseCalls = 0;
$wrapCalls = 0;
$GLOBALS['Data_Demo_dictA'] = 10;
$GLOBALS['Data_Demo_dictB'] = 5;
$GLOBALS['Data_Demo_mkBase'] = function($a, $b) use (&$baseCalls) { ++$baseCalls; return $a + $b; };
$GLOBALS['Data_Demo_useBase'] = fn($b, $y) => $b + $y;
$GLOBALS['Data_Demo_mkWrap'] = function($b, $fn) use (&$wrapCalls) { ++$wrapCalls; return (object)['base' => $b, 'fn' => $fn]; };
$GLOBALS['Data_Demo_runNeg'] = fn($w, $x) => ($w->fn)($x) - $w->base;
$GLOBALS['Data_Demo_runPos'] = fn($w, $x) => ($w->fn)($x) + $w->base;
if (\\Demo\\majDemo_chained(7) !== 37) throw new \\Exception('chained pos 1');
if (\\Demo\\majDemo_chained(3) !== 33) throw new \\Exception('chained pos 2');
if (\\Demo\\majDemo_chained(-4) !== -4) throw new \\Exception('chained neg');
if ($baseCalls !== 1 || $wrapCalls !== 1) throw new \\Exception("base=$baseCalls wrap=$wrapCalls");
`,
  );
});

test('HoistCafs: never hoists calls to arbitrary user modules inside loops (no module-name blacklist)', () => {
  // User module `App.Clock` (not in Data/Control/Record/Foreign.Object) must never
  // have its calls hoisted out of a TCO loop, even if its arguments are closed.
  const loopMod = new Tuple(
    'tickLoop',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lt(loc(0), lit(1)), loc(1))],
        app(v('tickLoop', 'Demo'), [
          add(loc(0), lit(-1)),
          add(loc(1), app(v('sample', 'App.Clock'), [lit(1), lit(2), lit(3)])),
        ]),
      ),
    ),
  );
  const php = render([{ recursive: true, bindings: [loopMod] }]);
  runPhp(
    php,
    `
$ticks = 0;
$GLOBALS['App_Clock_sample'] = function($a, $b, $c) use (&$ticks) {
  ++$ticks;
  return $ticks;
};
$res = \\Demo\\majDemo_tickmajLoop(3, 0);
if ($ticks !== 3 || $res !== 6) {
  throw new \\Exception("expected ticks=3 res=6, got ticks=$ticks res=$res");
}
`,
  );
});

test('HoistCafs: hoists proven-pure same-module combinator prefixes into per-call LICM slots across types', () => {
  // Pure same-module 2-arg combinator returning a proven-pure 1-arg closure
  // built from dictionary projection. Inside a TCO loop, its closed 2-stage
  // prefix `mkStep(dict, tag)` and pure closure stage `mkStep(dict, tag)(fn)`
  // hoist into per-call `$__phpurs_licm_` slots (never cross-call static CAF).
  const mkStep = new Tuple(
    'mkStep',
    abs([0, 1], abs([2], app(prop(loc(0), 'wrap'), [loc(1), loc(2)]))),
  );
  const runLoop = new Tuple(
    'runLoop',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lt(loc(0), lit(1)), loc(1))],
        app(v('runLoop', 'Demo'), [
          add(loc(0), lit(-1)),
          app(app(v('mkStep', 'Demo'), [v('stepDict', 'Data.Demo'), v('stepTag', 'Data.Demo')]), [
            v('stepBody', 'Data.Demo'),
            loc(1),
          ]),
        ]),
      ),
    ),
  );

  const php = render([
    { recursive: false, bindings: [mkStep] },
    { recursive: true, bindings: [runLoop] },
  ]);
  const loopSec = php.slice(
    php.indexOf('function majDemo_runmajLoop__phpurs_exact'),
    php.indexOf('function majDemo_runmajLoop('),
  );
  assert.match(loopSec, /\$__phpurs_licm_/, 'hoists pure local combinator prefix into LICM slot');
  assert.doesNotMatch(
    loopSec,
    /static \$__phpurs_caf_/,
    'same-module combinator LICM stays per-call, never cross-call static',
  );

  runPhp(
    php,
    `
$wrapCalls = 0;
$GLOBALS['Data_Demo_stepTag'] = 't';
$GLOBALS['Data_Demo_stepBody'] = fn($x) => $x;
$GLOBALS['Data_Demo_stepDict'] = (object)[
  'wrap' => function($tag, $f) use (&$wrapCalls) {
    ++$wrapCalls;
    return function($v) use ($f) { return $f($v); };
  },
];
$samples = [
  42,
  -0.0,
  INF,
  'hello',
  true,
  (object)['a' => 1, 'b' => 'ok'],
  (object)['tag' => 'Just', 'value0' => 9],
];
foreach ($samples as $idx => $val) {
  $before = $wrapCalls;
  $got = \\Demo\\majDemo_runmajLoop(5, $val);
  if ($got !== $val) throw new \\Exception("runLoop mismatch $idx");
  if ($wrapCalls - $before !== 1) {
    throw new \\Exception("expected 1 LICM init per call at $idx, got " . ($wrapCalls - $before));
  }
}
$beforeNan = $wrapCalls;
$gotNan = \\Demo\\majDemo_runmajLoop(3, NAN);
if (!is_nan($gotNan) || $wrapCalls - $beforeNan !== 1) throw new \\Exception('runLoop NaN');
$beforeNegZero = $wrapCalls;
$gotNegZero = \\Demo\\majDemo_runmajLoop(3, -0.0);
if (\\fdiv(1.0, $gotNegZero) !== -INF || $wrapCalls - $beforeNegZero !== 1) {
  throw new \\Exception('runLoop -0.0');
}
`,
  );
});

test('HoistCafs: rejects impure, throwing, recursive, or dynamic-call same-module functions from loop LICM', () => {
  // 1. Calls external user module -> impure -> must NOT hoist.
  const impureLocal = new Tuple(
    'impureLocal',
    abs([0, 1], app(v('tick', 'App.Clock'), [loc(0), loc(1)])),
  );
  // 2. Can throw -> impure -> must NOT hoist.
  const throwLocal = new Tuple(
    'throwLocal',
    abs([0, 1], new S.Branch([new S.Pair(lt(loc(0), lit(0)), new S.Fail('boom'))], loc(1))),
  );
  // 3. Self-recursive -> excluded by bottom-up fixpoint -> must NOT hoist.
  const recLocal = new Tuple(
    'recLocal',
    abs(
      [0],
      new S.Branch(
        [new S.Pair(lt(loc(0), lit(1)), lit(1))],
        add(lit(1), app(v('recLocal', 'Demo'), [add(loc(0), lit(-1))])),
      ),
    ),
  );
  // 4. Pure outer function returning a closure that invokes its own parameter ->
  //    returnsPureClosure must be false so 2nd-stage call is NOT hoisted.
  const invokeParam = new Tuple('invokeParam', abs([0], abs([1], app(loc(1), [loc(0)]))));

  const testLoops = [
    new Tuple(
      'loopImpure',
      abs(
        [0, 1],
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(1)), loc(1))],
          app(v('loopImpure', 'Demo'), [
            add(loc(0), lit(-1)),
            add(loc(1), app(v('impureLocal', 'Demo'), [lit(1), lit(2)])),
          ]),
        ),
      ),
    ),
    new Tuple(
      'loopThrow',
      abs(
        [0, 1],
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(1)), loc(1))],
          app(v('loopThrow', 'Demo'), [
            add(loc(0), lit(-1)),
            add(loc(1), app(v('throwLocal', 'Demo'), [lit(-1), lit(2)])),
          ]),
        ),
      ),
    ),
    new Tuple(
      'loopRec',
      abs(
        [0, 1],
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(1)), loc(1))],
          app(v('loopRec', 'Demo'), [
            add(loc(0), lit(-1)),
            add(loc(1), app(v('recLocal', 'Demo'), [lit(3)])),
          ]),
        ),
      ),
    ),
    new Tuple(
      'loopInvokeParam',
      abs(
        [0, 1],
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(1)), loc(1))],
          app(v('loopInvokeParam', 'Demo'), [
            add(loc(0), lit(-1)),
            add(
              loc(1),
              app(app(v('invokeParam', 'Demo'), [lit(10)]), [v('probe', 'Data.Demo'), loc(0)]),
            ),
          ]),
        ),
      ),
    ),
  ];

  const php = render([
    { recursive: false, bindings: [impureLocal, throwLocal, invokeParam] },
    { recursive: true, bindings: [recLocal] },
    ...testLoops.map((b) => ({ recursive: true, bindings: [b] })),
  ]);

  const sec = (name) =>
    php.slice(
      php.indexOf(`function majDemo_${name}__phpurs_exact`),
      php.indexOf(`function majDemo_${name}(`),
    );
  assert.doesNotMatch(sec('loopmajImpure'), /\$__phpurs_licm_/, 'impure local not hoisted');
  assert.doesNotMatch(sec('loopmajThrow'), /\$__phpurs_licm_/, 'throwing local not hoisted');
  assert.doesNotMatch(sec('loopmajRec'), /\$__phpurs_licm_/, 'recursive local not hoisted');

  runPhp(
    php,
    `
$ticks = 0;
$GLOBALS['App_Clock_tick'] = function($a, $b) use (&$ticks) { ++$ticks; return $ticks; };
if (\\Demo\\majDemo_loopmajImpure(3, 0) !== 6 || $ticks !== 3) {
  throw new \\Exception("impure ticks=$ticks");
}
// Zero-iteration loop must NOT throw even if loop body calls throwLocal(-1, 2).
if (\\Demo\\majDemo_loopmajThrow(0, 99) !== 99) throw new \\Exception('throw 0-iter');
$threw = false;
try { \\Demo\\majDemo_loopmajThrow(1, 0); } catch (\\Throwable $e) { $threw = true; }
if (!$threw) throw new \\Exception('throw 1-iter did not throw');
if (\\Demo\\majDemo_loopmajRec(3, 0) !== 12) throw new \\Exception('recLocal');
$probeCalls = 0;
$GLOBALS['Data_Demo_probe'] = function($base) use (&$probeCalls) {
  ++$probeCalls;
  return fn($i) => $base + $i;
};
$got = \\Demo\\majDemo_loopmajInvokemajParam(3, 0);
if ($probeCalls !== 3 || $got !== 36) {
  throw new \\Exception("invokeParam probeCalls=$probeCalls got=$got");
}
`,
  );
});
