// Regression tests for Simplify.OrdDeforest and Simplify.Trichotomy:
// - Primitive Ord compare + isTag deforestation
// - 2-level lexicographical Ordering deforestation (scalars and Accessor paths)
// - Total-order trichotomy folding with Number NaN safety preservation.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  v,
  loc,
  lit,
  litBool,
  app,
  abs,
  let_,
  branch,
  fail,
  nonRec,
  prop,
  tupleField,
  ordImpl,
  ordImplU,
  isTag,
  render,
  runPhp,
  runPhpWithStubs,
  orderingStub,
} from '../fixtures/tast-builders.mjs';

test('Simplify.OrdDeforest: primitive ordInt.compare + isTag LT lowers to native <', () => {
  const ordDeforest = abs(
    [0, 1],
    isTag('LT', 'Data.Ordering', app(prop(v('ordInt', 'Data.Ord'), 'compare'), [loc(0), loc(1)])),
  );
  const php = render([nonRec('ordDeforest', ordDeforest)]);
  assert.doesNotMatch(php, /Data_Ord_ordInt/, 'ordInt.compare + isTag LT deforested to <');
  assert.match(php, /\(\$x0_0 < \$x1_1\)/, 'native < emitted');
  runPhp(
    php,
    `
if (\\Demo\\majDemo_ordmajDeforest(1, 2) !== true || \\Demo\\majDemo_ordmajDeforest(2, 2) !== false) throw new \\Exception('ordDeforest');
`,
  );
});

test('Simplify.OrdDeforest: 2-level lexicographical Ordering deforestation on scalar variables', () => {
  const lexLt = abs(
    [0, 1, 2, 3],
    let_(
      4,
      ordImplU('ordIntImpl', loc(0), loc(2)),
      let_(
        5,
        branch(
          [[isTag('EQ', 'Data.Ordering', loc(4)), ordImplU('ordIntImpl', loc(1), loc(3))]],
          loc(4),
        ),
        branch([[isTag('LT', 'Data.Ordering', loc(5)), litBool(true)]], litBool(false)),
      ),
    ),
  );
  const php = render([nonRec('lexLt', lexLt)]);
  assert.doesNotMatch(php, /Data_Ordering_/, 'expected 2-level lex Ordering completely deforested');
  runPhpWithStubs(
    php,
    `
    $got = [
      \\Demo\\majDemo_lexmajLt__phpurs_exact(1, 9, 2, 0),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 0, 1, 9),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 3, 2, 5),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 5, 2, 5),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 7, 2, 5),
    ];
    if ($got !== [true, false, true, false, false]) { throw new \\Exception('mismatch: ' . json_encode($got)); }
    `,
  );
});

test('Simplify.OrdDeforest: lex-Ord on Accessor paths, total-order trichotomy, and Number NaN guard', () => {
  const cmpPair = abs(
    [0, 1],
    let_(
      2,
      ordImpl('ordIntImpl', tupleField(loc(0), 0), tupleField(loc(1), 0)),
      let_(
        3,
        branch(
          [
            [
              isTag('EQ', 'Data.Ordering', loc(2, 'c1')),
              ordImpl('ordStringImpl', tupleField(loc(0), 1), tupleField(loc(1), 1)),
            ],
          ],
          loc(2, 'c1'),
        ),
        branch(
          [
            [isTag('LT', 'Data.Ordering', loc(3, 'c2')), lit(-1)],
            [isTag('GT', 'Data.Ordering', loc(3, 'c2')), lit(1)],
            [isTag('EQ', 'Data.Ordering', loc(3, 'c2')), lit(0)],
          ],
          fail('exhaust'),
        ),
        'c2',
      ),
      'c1',
    ),
  );

  // min on Int variables (total-order trichotomy -> single <= ternary)
  const minInt = abs(
    [0, 1],
    let_(
      2,
      ordImpl('ordIntImpl', loc(0), loc(1)),
      branch(
        [
          [isTag('LT', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('EQ', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('GT', 'Data.Ordering', loc(2, 'c')), loc(1)],
        ],
        fail('exhaust'),
      ),
      'c',
    ),
  );

  // min on Number variables (must NOT fold trichotomy due to NaN)
  const minNum = abs(
    [0, 1],
    let_(
      2,
      ordImpl('ordNumberImpl', loc(0), loc(1)),
      branch(
        [
          [isTag('LT', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('EQ', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('GT', 'Data.Ordering', loc(2, 'c')), loc(1)],
        ],
        fail('exhaust'),
      ),
      'c',
    ),
  );

  const php = render([
    nonRec('cmpPair', cmpPair),
    nonRec('minInt', minInt),
    nonRec('minNum', minNum),
  ]);

  const cmpSlice = php.slice(php.indexOf('// Demo_cmpPair'), php.indexOf('// Demo_minInt'));
  assert.doesNotMatch(
    cmpSlice,
    /Data_Ordering_/,
    'expected lex-Ord on Tuple Accessors fully deforested',
  );
  const minIntSlice = php.slice(php.indexOf('// Demo_minInt'), php.indexOf('// Demo_minNum'));
  assert.doesNotMatch(
    minIntSlice,
    /throw new \\Exception/,
    'expected Int trichotomy folded without throw',
  );
  assert.match(minIntSlice, /<=/, 'expected merged <= comparison for minInt');
  const minNumSlice = php.slice(php.indexOf('// Demo_minNum'));
  assert.match(
    minNumSlice,
    /throw new \\Exception/,
    'expected Number trichotomy NOT folded (NaN safety)',
  );

  runPhpWithStubs(
    php,
    `
$mk = fn($a, $b) => (object)["value0" => $a, "value1" => $b];
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(1, "a"), $mk(1, "b")) !== -1) throw new Exception("lt");
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(1, "b"), $mk(1, "b")) !== 0) throw new Exception("eq");
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(2, "a"), $mk(1, "z")) !== 1) throw new Exception("gt");
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(1, "01"), $mk(1, "1")) !== -1) throw new Exception("numeric str lt");
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(1, "10"), $mk(1, "2")) !== -1) throw new Exception("numeric str 10 vs 2");
if (\\Demo\\majDemo_minmajInt__phpurs_exact(7, 3) !== 3) throw new Exception("min1");
if (\\Demo\\majDemo_minmajInt__phpurs_exact(3, 3) !== 3) throw new Exception("min2");
if (\\Demo\\majDemo_minmajInt__phpurs_exact(2, 9) !== 2) throw new Exception("min3");
// IEEE-754 NaN comparisons must hit GT arm (never Failed pattern match):
if (!\\is_nan(\\Demo\\majDemo_minmajNum__phpurs_exact(-\\INF, \\NAN))) throw new Exception("minNum -Inf NaN");
if (\\Demo\\majDemo_minmajNum__phpurs_exact(\\NAN, -\\INF) !== -\\INF) throw new Exception("minNum NaN -Inf");
if (!\\is_nan(\\Demo\\majDemo_minmajNum__phpurs_exact(\\NAN, \\NAN))) throw new Exception("minNum NaN NaN");
if (\\Demo\\majDemo_minmajNum__phpurs_exact(1.0, 2.0) !== 1.0) throw new Exception("minNum 1 2");
if (\\Demo\\majDemo_minmajNum__phpurs_exact(-0.0, 0.0) !== -0.0) throw new Exception("minNum -0 0");
`,
    orderingStub,
  );
});

test('Simplify.OrdDeforest: direct isTag GT on ordNumber matches NaN without pattern-match crash', () => {
  const isNumGt = abs(
    [0, 1],
    isTag('GT', 'Data.Ordering', ordImpl('ordNumberImpl', loc(0), loc(1))),
  );
  const cmpNum3 = abs(
    [0, 1],
    let_(
      2,
      ordImpl('ordNumberImpl', loc(0), loc(1)),
      branch(
        [
          [isTag('LT', 'Data.Ordering', loc(2, 'o')), lit(-1)],
          [isTag('EQ', 'Data.Ordering', loc(2, 'o')), lit(0)],
          [isTag('GT', 'Data.Ordering', loc(2, 'o')), lit(1)],
        ],
        fail('Failed pattern match'),
      ),
      'o',
    ),
  );
  const php = render([nonRec('isNumGt', isNumGt), nonRec('cmpNum3', cmpNum3)]);
  runPhpWithStubs(
    php,
    `
$vals = [-\\INF, -1.0, -0.0, 0.0, 1.0, \\INF, \\NAN];
foreach ($vals as $x) {
  foreach ($vals as $y) {
    $expected = ($x < $y) ? -1 : ($x === $y ? 0 : 1);
    if (\\Demo\\majDemo_cmpmajNum3__phpurs_exact($x, $y) !== $expected) {
      throw new \\Exception("cmpNum3 mismatch for $x vs $y");
    }
    if (\\Demo\\majDemo_ismajNummajGt__phpurs_exact($x, $y) !== ($expected === 1)) {
      throw new \\Exception("isNumGt mismatch for $x vs $y");
    }
  }
}
`,
    orderingStub,
  );
});

test('Simplify.OrdDeforest: drops redundant 3rd arm on total-order lex Ord and keeps Number NaN guard', () => {
  const mkLexCompare = (op1, op2) =>
    abs(
      [1, 2],
      let_(
        3,
        ordImpl(op1, prop(loc(1), 'a'), prop(loc(2), 'a')),
        let_(
          4,
          branch(
            [
              [
                isTag('EQ', 'Data.Ordering', loc(3, 'c1')),
                ordImpl(op2, prop(loc(1), 'b'), prop(loc(2), 'b')),
              ],
            ],
            loc(3, 'c1'),
          ),
          branch(
            [
              [isTag('LT', 'Data.Ordering', loc(4, 'c2')), lit(-1)],
              [isTag('GT', 'Data.Ordering', loc(4, 'c2')), lit(1)],
              [isTag('EQ', 'Data.Ordering', loc(4, 'c2')), lit(0)],
            ],
            fail('Failed pattern match'),
          ),
          'c2',
        ),
        'c1',
      ),
    );

  const php = render([
    nonRec('cmpTotal', mkLexCompare('ordIntImpl', 'ordStringImpl')),
    nonRec('cmpNum', mkLexCompare('ordNumberImpl', 'ordIntImpl')),
  ]);

  const totalSec = php.slice(
    php.indexOf('function majDemo_cmpmajTotal__phpurs_exact'),
    php.indexOf('function majDemo_cmpmajTotal('),
  );
  const numSec = php.slice(
    php.indexOf('function majDemo_cmpmajNum__phpurs_exact'),
    php.indexOf('function majDemo_cmpmajNum('),
  );
  assert.doesNotMatch(
    totalSec,
    /Failed pattern match/,
    'total-order lex Ord drops redundant 3rd arm and Fail',
  );
  assert.match(numSec, /Failed pattern match/, 'Number lex Ord retains 3rd arm for NaN safety');

  runPhpWithStubs(
    php,
    `
$a = (object)['a' => 1, 'b' => 'alpha'];
$b = (object)['a' => 1, 'b' => 'beta'];
$c = (object)['a' => 2, 'b' => 'alpha'];
if (\\Demo\\majDemo_cmpmajTotal__phpurs_exact($a, $b) !== -1) { exit(1); }
if (\\Demo\\majDemo_cmpmajTotal__phpurs_exact($c, $a) !== 1) { exit(1); }
if (\\Demo\\majDemo_cmpmajTotal__phpurs_exact($a, $a) !== 0) { exit(1); }
$nNan = (object)['a' => \\NAN, 'b' => 1];
$nInf = (object)['a' => -\\INF, 'b' => 1];
$nOne = (object)['a' => 1.0, 'b' => 2];
if (\\Demo\\majDemo_cmpmajNum__phpurs_exact($nInf, $nNan) !== 1) { exit(2); }
if (\\Demo\\majDemo_cmpmajNum__phpurs_exact($nNan, $nInf) !== 1) { exit(3); }
if (\\Demo\\majDemo_cmpmajNum__phpurs_exact($nNan, $nNan) !== 1) { exit(4); }
if (\\Demo\\majDemo_cmpmajNum__phpurs_exact($nInf, $nOne) !== -1) { exit(5); }
if (\\Demo\\majDemo_cmpmajNum__phpurs_exact($nOne, $nOne) !== 0) { exit(6); }
`,
    orderingStub,
  );
});
