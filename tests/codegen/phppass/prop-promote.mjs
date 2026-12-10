// Regression tests for Phpurs.PhpPass.PropPromote:
// - Clone peeling for TcoRecordOpt.InPlace loops and single-object property register promotion
// - Soundness refusals (two-object aliasing, escaping object var, STArray indexing, fallthrough loop)
// - LicmProps read-only record hoisting with 0-trip guard
// - PeelLicm one-time init peeling out of TCO and PhpWhile loops
// - LicmAdt depth 1..2 invariant ADT field hoisting with 0-trip guard.
import assert from 'node:assert/strict';
import test from 'node:test';
import * as PropPromote from '../../../output/Phpurs.PhpPass.PropPromote/index.js';
import * as PeelLicm from '../../../output/Phpurs.PhpPass.PropPromote.PeelLicm/index.js';
import {
  execPhpCode,
  execPhpWithRuntime,
  stripPhpModuleWrapper,
  withRuntime,
} from '../fixtures/runtime.mjs';
import {
  Ast,
  v,
  int,
  str,
  bool,
  nil,
  bin,
  un,
  assign,
  assignExpr,
  ret,
  prop,
  recProp,
  idx,
  instOf,
  if_,
  while_,
  label,
  goto_,
  throw_,
  call,
  fn,
  privFn,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

test('PropPromote: clone peeling, property promotion, and soundness refusals', () => {
  // 1. TcoRecordOpt.InPlace loop: clone peeled once, then ->a promoted to register.
  const recInc = privFn(
    'rec_inc',
    ['rec', 'n'],
    [
      assign('__owned_0', bool(false)),
      label('tco_loop_0'),
      if_(bin('<=', v('n'), int(0)), [ret(v('rec'))]),
      if_(
        un('!', v('__owned_0')),
        [assign('obj', new Ast.PhpClone(v('rec'))), assign('__owned_0', bool(true))],
        [assign('obj', v('rec'))],
      ),
      assignExpr(recProp(v('obj'), 'a'), bin('+', recProp(v('obj'), 'a'), int(1))),
      assign('rec', v('obj')),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  // 2. Conditional write without prior read: must init from property so original value survives.
  const condWrite = privFn(
    'cond_write',
    ['ref', 'n', 'hit'],
    [
      label('tco_loop_0'),
      if_(bin('<=', v('n'), int(0)), [ret(v('ref'))]),
      if_(bin('===', v('n'), v('hit')), [assignExpr(prop(v('ref'), 'value'), int(99))]),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  // 3. Two-object aliasing refusal: r1 and r2 may be the same object.
  const twoObj = privFn(
    'two_obj',
    ['r1', 'r2', 'n'],
    [
      label('tco_loop_0'),
      if_(bin('<=', v('n'), int(0)), [ret(prop(v('r1'), 'value'))]),
      assignExpr(prop(v('r1'), 'value'), bin('+', prop(v('r2'), 'value'), int(1))),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  // 4. Bare-object escape refusal: $snap = clone $r inside loop must see live updates.
  const escapeObj = privFn(
    'escape_obj',
    ['r', 'n'],
    [
      assign('acc', int(0)),
      label('tco_loop_0'),
      if_(bin('<=', v('n'), int(0)), [ret(v('acc'))]),
      assignExpr(prop(v('r'), 'value'), v('n')),
      assign('snap', new Ast.PhpClone(v('r'))),
      assign('acc', bin('+', v('acc'), prop(v('snap'), 'value'))),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  // 5. STArray indexing refusal: $arr->value[$i] must NOT be promoted.
  const stArr = privFn(
    'st_arr_write',
    ['arr', 'n'],
    [
      label('tco_loop_0'),
      if_(bin('<=', v('n'), int(0)), [ret(v('arr'))]),
      assignExpr(idx(prop(v('arr'), 'value'), bin('-', v('n'), int(1))), v('n')),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  // 6. Fallthrough loop refusal: conditional goto at bottom falls through to afterLoop.
  const fallthrough = privFn(
    'fallthrough_loop',
    ['ref', 'n'],
    [
      label('tco_loop_0'),
      if_(bin('===', v('n'), int(999)), [ret(int(-1))]),
      assignExpr(prop(v('ref'), 'value'), bin('+', prop(v('ref'), 'value'), int(1))),
      assign('n', bin('-', v('n'), int(1))),
      if_(bin('>', v('n'), int(0)), [goto_('tco_loop_0')]),
      ret(prop(v('ref'), 'value')),
    ],
  );

  const file = PropPromote.optimize(
    makePhpFile('PropTest', [recInc, condWrite, twoObj, escapeObj, stArr, fallthrough]),
  );
  const php = printPhp(file);

  const fnBlock = (name) => {
    const start = php.indexOf(`function ${name}(`);
    assert.ok(start >= 0, `missing function ${name}`);
    const next = php.indexOf('\nfunction ', start + 1);
    return next >= 0 ? php.slice(start, next) : php.slice(start);
  };
  assert.doesNotMatch(fnBlock('rec_inc'), /__owned_0/);
  assert.match(fnBlock('rec_inc'), /\$__pp_rec_a/);
  assert.match(fnBlock('cond_write'), /\$__pp_ref_value = \(\$ref\)->\{'value'\}/);
  assert.doesNotMatch(fnBlock('two_obj'), /\$__pp_/);
  assert.doesNotMatch(fnBlock('escape_obj'), /\$__pp_/);
  assert.doesNotMatch(fnBlock('st_arr_write'), /\$__pp_/);
  assert.doesNotMatch(fnBlock('fallthrough_loop'), /\$__pp_/);

  const out = execPhpWithRuntime(
    php,
    `
    $orig = (object)['a' => 10];
    $r0 = \\PropTest\\rec_inc($orig, 0);
    $r5 = \\PropTest\\rec_inc($orig, 5);
    $cw1 = (object)['value' => 7];
    \\PropTest\\cond_write($cw1, 5, 999);
    $cw2 = (object)['value' => 7];
    \\PropTest\\cond_write($cw2, 5, 3);
    $shared = (object)['value' => 10];
    $aliased = \\PropTest\\two_obj($shared, $shared, 4);
    $esc = (object)['value' => 0];
    $escSum = \\PropTest\\escape_obj($esc, 4);
    $arrObj = (object)['value' => [0, 0, 0]];
    \\PropTest\\st_arr_write($arrObj, 3);
    $ft = (object)['value' => 10];
    $ftRes = \\PropTest\\fallthrough_loop($ft, 3);
    echo json_encode([
      $r0 === $orig,
      $orig->a,
      $r5->a,
      $cw1->value,
      $cw2->value,
      $aliased,
      $escSum,
      $arrObj->value,
      $ftRes,
      $ft->value,
    ]);`,
  );
  assert.equal(out, '[true,10,15,7,99,14,10,[1,2,3],13,13]');
});

test('PropPromote.LicmProps: hoists read-only record accesses safely with 0-trip guard', () => {
  const runDecl = fn(
    'LpTest_run',
    ['cfg', 'n'],
    [
      assign('acc', int(0)),
      assign('i', int(0)),
      while_(bin('<', v('i'), v('n')), [
        assign('acc', bin('+', v('acc'), recProp(v('cfg'), 'step'))),
        assign('i', bin('+', v('i'), int(1))),
      ]),
      ret(v('acc')),
    ],
    'int',
  );
  const opt = PropPromote.optimize(makePhpFile('LpTest', [runDecl]));
  const php = printPhp(opt);
  assert.match(php, /\$__lp_cfg_step = \(\$cfg\)->\{'step'\}/, 'expected read-only prop hoisted');

  const out = execPhpCode(`<?php
${withRuntime('').replace(/^<\?php\s*/, '')}
${stripPhpModuleWrapper(php)}
echo json_encode([
  majLpmajTest_run((object)['step' => 7], 5),
  majLpmajTest_run(null, 0),
]);
`);
  assert.equal(out, JSON.stringify([35, 0]));
});

test('PropPromote.PeelLicm: preserves 0-trip laziness and peels one-time init out of TCO loop', () => {
  const goDecl = fn(
    'PeelTest_go',
    ['mkStep', { name: 'n', type_: 'int' }, { name: 'acc', type_: 'int' }],
    [
      assign('__phpurs_licm_0', nil),
      assign('__phpurs_licm_0_init', bool(false)),
      label('tco_loop_Demo_go'),
      if_(bin('<=', v('n'), int(0)), [ret(v('acc'))]),
      if_(un('!', v('__phpurs_licm_0_init')), [
        assign('__phpurs_licm_0', call(v('mkStep'), [])),
        assign('__phpurs_licm_0_init', bool(true)),
      ]),
      assign('__tco_n', bin('-', v('n'), int(1))),
      assign('__tco_acc', bin('+', v('acc'), v('__phpurs_licm_0'))),
      assign('n', v('__tco_n')),
      assign('acc', v('__tco_acc')),
      goto_('tco_loop_Demo_go'),
    ],
    'int',
  );
  const opt = PropPromote.optimize(makePhpFile('PeelTest', [goDecl]));
  const php = printPhp(opt);
  assert.doesNotMatch(
    php,
    /__phpurs_licm_0_init/,
    'expected licm init flag eliminated after peeling',
  );

  const out = execPhpCode(`<?php
${withRuntime('').replace(/^<\?php\s*/, '')}
${stripPhpModuleWrapper(php)}
$calls = 0;
$mk = function() use (&$calls) { $calls++; return 7; };
$r0 = majPeelmajTest_go($mk, 0, 100);
$c0 = $calls;
$r5 = majPeelmajTest_go($mk, 5, 10);
$c5 = $calls;
echo json_encode([$r0, $c0, $r5, $c5]);
`);
  assert.equal(out, JSON.stringify([100, 0, 45, 1]));
});

test('PropPromote.PeelLicm: peels LICM null guard out of PhpWhile loop', () => {
  const licmWhile = [
    assign('__phpurs_licm_0', nil),
    assign('i', int(0)),
    while_(bin('<', v('i'), v('n')), [
      if_(bin('===', v('__phpurs_licm_0'), nil), [assign('__phpurs_licm_0', int(42))]),
      assign('i', bin('+', v('i'), int(1))),
    ]),
    ret(v('__phpurs_licm_0')),
  ];
  const peeled = PeelLicm.peelLicmInits(licmWhile);
  const peeledPhp = printPhp(makePhpFile('Demo', [privFn('Demo_w', ['n'], peeled)]));
  const wLoop = peeledPhp.slice(peeledPhp.indexOf('while'));
  assert.doesNotMatch(wLoop, /=== null/, 'expected LICM null guard peeled out of PhpWhile loop');
});

test('PropPromote.LicmAdt: hoists depth 1..2 invariant ADT field paths with 0-trip guard', () => {
  const nodeCls = '\\Demo\\Demo_Node';
  const leafCls = '\\Demo\\Demo_Leaf';

  const lookupDecl = privFn(
    'Demo_bst',
    ['wrap', 'm'],
    [
      label('tco_loop_Demo_bst'),
      if_(instOf(v('m'), nodeCls), [
        assign('k', prop(prop(v('wrap'), 'value0'), 'value0')),
        assign('nk', prop(v('m'), 'value0')),
        if_(bin('<', v('k'), v('nk')), [
          assign('m', prop(v('m'), 'value1')),
          goto_('tco_loop_Demo_bst'),
        ]),
        if_(bin('>', v('k'), v('nk')), [
          assign('m', prop(v('m'), 'value2')),
          goto_('tco_loop_Demo_bst'),
        ]),
        ret(bool(true)),
      ]),
      if_(instOf(v('m'), leafCls), [ret(bool(false))]),
      throw_(str('fail')),
    ],
  );

  const php = printPhp(PropPromote.optimize(makePhpFile('Demo', [lookupDecl])));
  assert.match(
    php,
    /\$__la_0 = \(\(\$wrap\)->\{'value0'\}\)->\{'value0'\};/,
    'depth-2 invariant path hoisted',
  );
  const beforeLoop = php.slice(0, php.indexOf('tco_loop_Demo_bst:'));
  const insideLoop = php.slice(php.indexOf('tco_loop_Demo_bst:'));
  assert.match(
    beforeLoop,
    /if \(\$m instanceof \\Demo\\Demo_Node\)/,
    '0-trip guard wraps hoisted deref',
  );
  assert.doesNotMatch(insideLoop, /\$wrap/, 'loop body no longer dereferences $wrap');

  const out = execPhpCode(`<?php
namespace Demo {
class Demo_Leaf { public static $instance; }
Demo_Leaf::$instance = new Demo_Leaf();
class Demo_Node { public function __construct(public $value0, public $value1, public $value2) {} }
${stripPhpModuleWrapper(php)}
$leaf = Demo_Leaf::$instance;
$tree = new Demo_Node(10, new Demo_Node(5, $leaf, $leaf), new Demo_Node(15, $leaf, $leaf));
$w5 = (object)['value0' => (object)['value0' => 5]];
$w9 = (object)['value0' => (object)['value0' => 9]];
// Passing null as $wrap on $leaf verifies 0-trip laziness (no dereference warning/error).
echo json_encode([majDemo_bst(null, $leaf), majDemo_bst($w5, $tree), majDemo_bst($w9, $tree)]);
}
`);
  assert.deepEqual(JSON.parse(out), [false, true, false]);
});
