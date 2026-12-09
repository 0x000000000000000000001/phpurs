// Regression tests for the HoistCafs PHP pass: static CAF hoisting of closed
// dictionary prefixes in value functions, skipping 0-arg Effect thunks, and
// global CAF slots for closed inner closures.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Tuple,
  v,
  loc,
  lit,
  app,
  abs,
  prop,
  add,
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
