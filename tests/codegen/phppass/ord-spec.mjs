// Regression tests for the OrdSpec PHP pass: primitive comparator specialization,
// lexicographic OrdPair specialization, wrapper dispatch, PHP numeric-string parity,
// and custom fallback.
import assert from 'node:assert/strict';
import test from 'node:test';
import * as OrdSpec from '../../../output/Phpurs.PhpPass.OrdSpec/index.js';
import {
  Tuple,
  v,
  loc,
  lit,
  app,
  abs,
  let_,
  branch,
  ctor,
  productField,
  isTag,
  render,
  orderingStub,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';
import {
  v as pVar,
  bool as pBool,
  assign,
  ret,
  prop as pProp,
  recProp,
  instOf,
  if_,
  label,
  goto_,
  globalVar,
  call,
  fn,
  privFn,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

test('OrdSpec: primitive comparator specialization with numeric-string parity and custom fallback', () => {
  const cmp3 = new Tuple(
    'cmp3',
    abs(
      [0, 1, 2],
      let_(
        3,
        app(loc(0), [loc(1), loc(2)]),
        branch(
          [
            [isTag('LT', 'Data.Ordering', loc(3, 'o')), lit(-1)],
            [isTag('EQ', 'Data.Ordering', loc(3, 'o')), lit(0)],
          ],
          lit(1),
        ),
        'o',
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [cmp3] }]);
  assert.match(php, /__phpurs_ord_native/, 'OrdSpec specialized comparator worker');

  runPhpWithStubs(
    php,
    `
$primCmp = static function($x, $y) {
  return $x < $y ? \\Data\\Ordering\\Data_Ordering_LT::$instance
    : ($x === $y ? \\Data\\Ordering\\Data_Ordering_EQ::$instance
    : \\Data\\Ordering\\Data_Ordering_GT::$instance);
};
$GLOBALS['__phpurs_ord_int_cmp'] = $primCmp;
$GLOBALS['__phpurs_ord_str_cmp'] = $primCmp;
$revCmp = static function($x, $y) {
  return $x > $y ? \\Data\\Ordering\\Data_Ordering_LT::$instance
    : ($x === $y ? \\Data\\Ordering\\Data_Ordering_EQ::$instance
    : \\Data\\Ordering\\Data_Ordering_GT::$instance);
};
if (\\Demo\\majDemo_cmp3($primCmp, 1, 2) !== -1) throw new \\Exception('ordSpec int LT');
if (\\Demo\\majDemo_cmp3($primCmp, 2, 2) !== 0) throw new \\Exception('ordSpec int EQ');
if (\\Demo\\majDemo_cmp3($primCmp, 3, 2) !== 1) throw new \\Exception('ordSpec int GT');
// Critical PHP numeric-string edge case: "01" < "1" is false AND "01" === "1" is false -> GT!
if (\\Demo\\majDemo_cmp3($primCmp, '01', '1') !== 1) throw new \\Exception('ordSpec numeric string 01 vs 1');
if (\\Demo\\majDemo_cmp3($primCmp, '1', '01') !== 1) throw new \\Exception('ordSpec numeric string 1 vs 01');
if (\\Demo\\majDemo_cmp3($primCmp, 'a', 'b') !== -1) throw new \\Exception('ordSpec string LT');
// Custom non-primitive comparator must fall back cleanly.
if (\\Demo\\majDemo_cmp3($revCmp, 1, 2) !== 1 || \\Demo\\majDemo_cmp3($revCmp, 2, 1) !== -1) {
  throw new \\Exception('ordSpec custom fallback');
}
`,
    orderingStub,
  );
});

test('OrdSpec: OrdPair specialization with numeric-string parity and custom fallback', () => {
  const ordPairPrim = new Tuple(
    'ordPairPrim',
    abs(
      [0, 1],
      let_(
        2,
        app(v('ordIntImpl', 'Data.Ord'), [
          ctor('LT', 'Data.Ordering', []),
          ctor('EQ', 'Data.Ordering', []),
          ctor('GT', 'Data.Ordering', []),
          productField(loc(0), 'Tuple', 0, 'Data.Tuple'),
          productField(loc(1), 'Tuple', 0, 'Data.Tuple'),
        ]),
        branch(
          [
            [isTag('LT', 'Data.Ordering', loc(2, 'c')), ctor('LT', 'Data.Ordering', [])],
            [isTag('GT', 'Data.Ordering', loc(2, 'c')), ctor('GT', 'Data.Ordering', [])],
          ],
          app(v('ordStringImpl', 'Data.Ord'), [
            ctor('LT', 'Data.Ordering', []),
            ctor('EQ', 'Data.Ordering', []),
            ctor('GT', 'Data.Ordering', []),
            productField(loc(0), 'Tuple', 1, 'Data.Tuple'),
            productField(loc(1), 'Tuple', 1, 'Data.Tuple'),
          ]),
        ),
        'c',
      ),
    ),
  );
  const cmpPair = new Tuple(
    'cmpPair',
    abs(
      [0, 1, 2],
      let_(
        3,
        app(loc(0), [loc(1), loc(2)]),
        branch(
          [
            [isTag('LT', 'Data.Ordering', loc(3, 'r')), lit(-1)],
            [isTag('EQ', 'Data.Ordering', loc(3, 'r')), lit(0)],
          ],
          lit(1),
        ),
        'r',
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [ordPairPrim, cmpPair] }]);

  assert.match(php, /__phpurs_ord_pair_prim_cmp/, 'OrdSpec Phase C tags primitive pair comparator');
  assert.match(php, /cmpmajPair__phpurs_ord_pair/, 'OrdSpec generates OrdPair specialized clone');

  runPhpWithStubs(
    php,
    `
$pairCmp = $GLOBALS['Demo_ordPairPrim'];
$p1a = new \\Data\\Tuple\\Data_Tuple_Tuple(1, 'a');
$p1b = new \\Data\\Tuple\\Data_Tuple_Tuple(1, 'b');
$p2a = new \\Data\\Tuple\\Data_Tuple_Tuple(2, 'a');
$p01 = new \\Data\\Tuple\\Data_Tuple_Tuple(1, '01');
$p1s = new \\Data\\Tuple\\Data_Tuple_Tuple(1, '1');
if (\\Demo\\majDemo_cmpmajPair($pairCmp, $p1a, $p1b) !== -1) throw new \\Exception('ordPair LT');
if (\\Demo\\majDemo_cmpmajPair($pairCmp, $p1a, $p1a) !== 0) throw new \\Exception('ordPair EQ');
if (\\Demo\\majDemo_cmpmajPair($pairCmp, $p2a, $p1b) !== 1) throw new \\Exception('ordPair GT fst');
if (\\Demo\\majDemo_cmpmajPair($pairCmp, $p01, $p1s) !== 1) throw new \\Exception('ordPair numeric string 01 vs 1');
if (\\Demo\\majDemo_cmpmajPair($pairCmp, $p1s, $p01) !== 1) throw new \\Exception('ordPair numeric string 1 vs 01');
if (\\Demo\\majDemo_cmpmajPair($pairCmp, $p01, $p01) !== 0) throw new \\Exception('ordPair numeric string 01 vs 01');
$revPair = static fn($x, $y) => $x->value0 > $y->value0 ? \\Data\\Ordering\\Data_Ordering_LT::$instance : \\Data\\Ordering\\Data_Ordering_GT::$instance;
if (\\Demo\\majDemo_cmpmajPair($revPair, $p2a, $p1a) !== -1) throw new \\Exception('ordPair custom fallback');
`,
    orderingStub,
  );
});

test('OrdSpec: wrapper dispatches directly to __phpurs_ord_native clone', () => {
  const nodeCls = '\\Demo\\Demo_Node';
  const goDecl = privFn(
    'Demo_go',
    ['c', 'k', 'm'],
    [
      label('tco_loop_Demo_go'),
      if_(instOf(pVar('m'), nodeCls), [
        assign('ord', call(pVar('c'), [pVar('k'), pProp(pVar('m'), 'value0')])),
        if_(instOf(pVar('ord'), '\\Data\\Ordering\\Data_Ordering_LT'), [
          assign('m', pProp(pVar('m'), 'value1')),
          goto_('tco_loop_Demo_go'),
        ]),
        ret(pBool(true)),
      ]),
      ret(pBool(false)),
    ],
  );
  const wrapDecl = fn(
    'Demo_member',
    ['dict', 'k', 'm'],
    [
      assign('c', recProp(pVar('dict'), 'compare')),
      ret(call(globalVar('Demo', 'go'), [pVar('c'), pVar('k'), pVar('m')])),
    ],
  );
  const ordOpt = OrdSpec.optimize(makePhpFile('Demo', [goDecl, wrapDecl]));
  const ordPhp = printPhp(ordOpt);
  const memberSlice = ordPhp.slice(ordPhp.indexOf('// Demo_member'));
  assert.match(
    memberSlice,
    /__phpurs_ord_native/,
    'expected wrapper to dispatch directly to ord_native clone',
  );
});
