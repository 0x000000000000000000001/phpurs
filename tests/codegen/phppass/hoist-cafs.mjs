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
