// Regression tests for Phpurs.PhpPass.BranchClean and non-callable closure
// return propagation:
// - Dead code after goto/return/throw, unused label removal
// - Tail-branch slot lowering (single and multi-assignment ReturnUnbox out-params)
// - Simple non-tail branch folding into ternary
// - Mutually-exclusive closed-ADT hot-arm reordering, >=4-arm switch($v::class),
//   and total-order trichotomy folding
// - Acyclic TCO temp elimination (preserving swap cycles) and immutable property CSE
// - Non-callable ADT/scalar return propagation for closures.
// (Refine, TcoTemps scheduling, SnocCow, and CopyCompact tests live in branch-clean-refine-tco.mjs.)
import assert from 'node:assert/strict';
import test from 'node:test';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import { buildClosedAdtMap } from '../../../output/Phpurs.PhpPass.BranchClean.TcoTemps/index.js';
import { execPhpCode, execPhpWithRuntime, stripPhpModuleWrapper } from '../fixtures/runtime.mjs';
import { S, T, Just, Tuple, makeModule, renderModule } from '../fixtures/tast-builders.mjs';
import {
  v,
  int,
  num,
  str,
  nil,
  bin,
  assign,
  ret,
  prop,
  instOf,
  if_,
  label,
  goto_,
  throw_,
  raw,
  fn,
  privFn,
  uncurriedFn,
  emptyMap,
  makePhpFile,
  printPhp,
  closedAdtMap,
} from '../fixtures/php-ast-builders.mjs';

test('BranchClean: tail-branch direct return, fallthrough refusal, simple ternary, unused labels', () => {
  const tailFn = privFn(
    'tail_branch',
    [{ name: 'x', type_: 'int' }],
    [
      label('tco_loop_unused'),
      assign('__t0', nil),
      if_(bin('>', v('x'), int(0)), [
        assign('__t1', nil),
        if_(bin('>', v('x'), int(10)), [assign('__t1', int(2)), goto_('end_branch_1')]),
        assign('__t1', int(1)),
        label('end_branch_1'),
        assign('__t0', v('__t1')),
        goto_('end_branch_0'),
      ]),
      assign('__t0', int(0)),
      label('end_branch_0'),
      ret(v('__t0')),
    ],
    'int',
  );

  const fallthroughFn = privFn(
    'fallthrough_refusal',
    [{ name: 'c', type_: 'bool' }],
    [
      assign('__t0', nil),
      if_(v('c'), [assign('__t0', int(1))]),
      assign('__t0', int(2)),
      label('end_branch_0'),
      ret(v('__t0')),
    ],
    'int',
  );

  const ternaryFn = privFn(
    'simple_ternary',
    [{ name: 'x', type_: 'int' }],
    [
      assign('__t5', nil),
      if_(bin('>', v('x'), int(0)), [assign('__t5', int(10)), goto_('end_branch_5')]),
      assign('__t5', int(20)),
      label('end_branch_5'),
      ret(bin('+', v('__t5'), int(1))),
    ],
    'int',
  );

  const closedAdts = buildClosedAdtMap('CleanAst')('CleanAst_')([]);
  const file = BranchClean.optimize(closedAdts)(
    makePhpFile('CleanAst', [tailFn, fallthroughFn, ternaryFn]),
  );

  const php = printPhp(file);
  assert.doesNotMatch(php, /tco_loop_unused/);
  assert.doesNotMatch(php, /tail_branch[\s\S]*?end_branch_/);
  assert.match(php, /simple_ternary[\s\S]*?\? 10 : 20/);

  const out = execPhpWithRuntime(
    php,
    `echo json_encode([
      \\CleanAst\\tail_branch(20),
      \\CleanAst\\tail_branch(5),
      \\CleanAst\\tail_branch(-1),
      \\CleanAst\\fallthrough_refusal(true),
      \\CleanAst\\fallthrough_refusal(false),
      \\CleanAst\\simple_ternary(3),
      \\CleanAst\\simple_ternary(0),
    ]);`,
  );
  assert.equal(out, '[2,1,0,2,2,11,21]');
});

test('BranchClean: eliminates multi-assignment tail-branch slots (ReturnUnbox out-params)', () => {
  const splitDecl = uncurriedFn(
    'SlotTest_split',
    [
      { name: 'x', type_: 'int' },
      { name: '&__phpurs_ro_1', type_: '' },
    ],
    [
      assign('__t0', nil),
      if_(bin('<', v('x'), int(0)), [
        assign('__t0', int(-1)),
        assign('__phpurs_ro_1', bin('-', int(0), v('x'))),
        goto_('end_branch_0'),
      ]),
      assign('__t0', int(1)),
      assign('__phpurs_ro_1', v('x')),
      label('end_branch_0'),
      ret(v('__t0')),
    ],
  );
  const opt = BranchClean.optimize(emptyMap)(makePhpFile('SlotTest', [splitDecl]));
  const php = printPhp(opt);
  assert.doesNotMatch(php, /end_branch_0/, 'expected tail branch slot and label eliminated');
  assert.doesNotMatch(php, /\$__t0/, 'expected __t0 eliminated');
});

test('BranchClean: hot-arm reordering, TCO temp elimination (preserving cycles), and property CSE', () => {
  const closedAdts = buildClosedAdtMap('LoopAst')('LoopAst_')([
    {
      name: 'MyList',
      constructors: [
        { name: 'Nil', fields: [] },
        { name: 'Cons', fields: [T.Int.value, T.Any.value] },
      ],
    },
  ]);

  const sumFn = privFn(
    'sum_pos',
    ['l', { name: 'acc', type_: 'int' }],
    [
      label('tco_loop_sum'),
      if_(instOf(v('l'), '\\LoopAst\\LoopAst_Nil'), [ret(v('acc'))]),
      if_(instOf(v('l'), '\\LoopAst\\LoopAst_Cons'), [
        if_(bin('>', prop(v('l'), 'value0'), int(0)), [
          assign('__tco_0', prop(v('l'), 'value1')),
          assign('__tco_1', bin('+', v('acc'), prop(v('l'), 'value0'))),
          assign('l', v('__tco_0')),
          assign('acc', v('__tco_1')),
          goto_('tco_loop_sum'),
          assign('__t9', nil),
        ]),
        assign('__tco_2', prop(v('l'), 'value1')),
        assign('l', v('__tco_2')),
        goto_('tco_loop_sum'),
      ]),
      throw_(raw('"Failed pattern match at " . __FILE__ . ":" . __LINE__')),
    ],
    'int',
  );

  const swapCycleFn = privFn(
    'swap_cycle',
    [
      { name: 'n', type_: 'int' },
      { name: 'a', type_: 'int' },
      { name: 'b', type_: 'int' },
    ],
    [
      label('tco_loop_swap'),
      if_(bin('<=', v('n'), int(0)), [ret(bin('+', bin('*', v('a'), int(10)), v('b')))]),
      assign('__tco_0', bin('-', v('n'), int(1))),
      assign('__tco_1', v('b')),
      assign('__tco_2', v('a')),
      assign('n', v('__tco_0')),
      assign('a', v('__tco_1')),
      assign('b', v('__tco_2')),
      goto_('tco_loop_swap'),
    ],
    'int',
  );

  const file = BranchClean.optimize(closedAdts)(
    makePhpFile('LoopAst', [sumFn, swapCycleFn], {
      rawDecls: [
        'final class LoopAst_Nil { public static $instance; public function __construct() {} } LoopAst_Nil::$instance = new LoopAst_Nil();',
        'final class LoopAst_Cons { public function __construct(public $value0, public $value1) {} }',
      ],
    }),
  );

  const php = printPhp(file);
  const sumBody = php.slice(php.indexOf('function sum_pos'), php.indexOf('function swap_cycle'));
  assert.ok(
    sumBody.indexOf('LoopAst_Cons') < sumBody.indexOf('LoopAst_Nil'),
    'hot TCO back-edge Cons arm moves ahead of exit Nil arm',
  );
  assert.doesNotMatch(sumBody, /\$__tco_/, 'acyclic TCO temps eliminated');
  assert.match(sumBody, /\$__cse_0 = \(\$l\)->\{'value0'\}/, 'repeated value0 hoisted via CSE');
  assert.doesNotMatch(sumBody, /\$__t9/, 'dead code after goto stripped');

  const out = execPhpWithRuntime(
    php,
    `
$xs = new \\LoopAst\\LoopAst_Cons(5, new \\LoopAst\\LoopAst_Cons(-2, new \\LoopAst\\LoopAst_Cons(7, \\LoopAst\\LoopAst_Nil::$instance)));
$badThrew = false;
try { \\LoopAst\\sum_pos((object)[], 0); } catch (\\Exception $e) { $badThrew = str_contains($e->getMessage(), 'Failed pattern match'); }
echo json_encode([
  \\LoopAst\\sum_pos($xs, 0),
  $badThrew,
  \\LoopAst\\swap_cycle(1, 3, 7),
  \\LoopAst\\swap_cycle(2, 3, 7),
]);
`,
  );
  assert.equal(out, '[12,true,73,37]');
});

test('BranchClean.AdtDispatch: >=4-arm switch($v::class), 3-tier hot-arm order, and trichotomy fold', () => {
  const mkArm = (cls, res) => if_(instOf(v('x'), cls), [ret(res)]);
  const swDecl = fn(
    'Demo_sw',
    ['x'],
    [
      mkArm('\\Demo\\C0', int(10)),
      mkArm('\\Demo\\C1', int(20)),
      mkArm('\\Demo\\C2', int(30)),
      mkArm('\\Demo\\C3', int(40)),
      throw_(str('Failed pattern match')),
    ],
  );
  const hotDecl = fn(
    'Demo_hot',
    ['t'],
    [
      if_(instOf(v('t'), '\\Demo\\Leaf'), [ret(int(0))]),
      if_(instOf(v('t'), '\\Demo\\Node'), [ret(prop(v('t'), 'value0'))]),
      throw_(str('Failed pattern match')),
    ],
  );
  const triIntDecl = fn(
    'Demo_triInt',
    [{ name: 'a', type_: 'int' }],
    [
      assign('__t0', nil),
      if_(bin('<', v('a'), int(0)), [assign('__t0', int(0)), goto_('end_tri')]),
      if_(bin('===', v('a'), int(0)), [assign('__t0', int(0)), goto_('end_tri')]),
      if_(bin('>', v('a'), int(0)), [assign('__t0', v('a')), goto_('end_tri')]),
      throw_(str('Failed pattern match')),
      label('end_tri'),
      ret(v('__t0')),
    ],
    'int',
  );
  const triFloatDecl = fn(
    'Demo_triFloat',
    [{ name: 'a', type_: 'float' }],
    [
      assign('__t1', nil),
      if_(bin('<', v('a'), num(0.0)), [assign('__t1', int(0)), goto_('end_trif')]),
      if_(bin('===', v('a'), num(0.0)), [assign('__t1', int(0)), goto_('end_trif')]),
      if_(bin('>', v('a'), num(0.0)), [assign('__t1', int(1)), goto_('end_trif')]),
      throw_(str('Failed pattern match')),
      label('end_trif'),
      ret(v('__t1')),
    ],
    'int',
  );

  const closedAdts = closedAdtMap([['\\Demo\\Leaf', '\\Demo\\Node']]);
  const opt = BranchClean.optimize(closedAdts)(
    makePhpFile('Demo', [swDecl, hotDecl, triIntDecl, triFloatDecl]),
  );
  const php = printPhp(opt);
  assert.match(php, /switch \(\$x::class\)/, 'expected >=4-arm switch($x::class)');
  assert.match(php, /\\is_object\(\$x\)/, 'expected is_object guard before switch($x::class)');
  const nodePos = php.indexOf('instanceof \\Demo\\Node');
  const leafPos = php.indexOf('instanceof \\Demo\\Leaf');
  assert.ok(nodePos > 0 && leafPos > nodePos, 'expected Node checked before Leaf');
  assert.match(
    php,
    /majDemo_trimajInt[\s\S]*?>[\s\S]*?\? \$a : 0/,
    'expected Int trichotomy folded',
  );
  assert.match(
    php,
    /majDemo_trimajFloat[\s\S]*?throw new \\Exception\("Failed pattern match"\)/,
    'expected Float trichotomy preserved for NaN safety',
  );

  const out = execPhpCode(`<?php
namespace Demo {
  final class C0 {}
  final class C1 {}
  final class C2 {}
  final class C3 {}
  final class Other {}
  final class Leaf {}
  final class Node { public function __construct(public $value0) {} }
  ${stripPhpModuleWrapper(php)}
}
namespace {
  $caughtNull = false;
  try { \\Demo\\majDemo_sw(null); } catch (\\Exception $e) { $caughtNull = $e->getMessage() === 'Failed pattern match'; }
  $caughtOther = false;
  try { \\Demo\\majDemo_sw(new \\Demo\\Other()); } catch (\\Exception $e) { $caughtOther = $e->getMessage() === 'Failed pattern match'; }
  $caughtNan = false;
  try { \\Demo\\majDemo_trimajFloat(NAN); } catch (\\Exception $e) { $caughtNan = $e->getMessage() === 'Failed pattern match'; }
  echo json_encode([
    \\Demo\\majDemo_sw(new \\Demo\\C0()),
    \\Demo\\majDemo_sw(new \\Demo\\C3()),
    $caughtNull,
    $caughtOther,
    \\Demo\\majDemo_hot(new \\Demo\\Node(77)),
    \\Demo\\majDemo_hot(new \\Demo\\Leaf()),
    \\Demo\\majDemo_trimajInt(-5),
    \\Demo\\majDemo_trimajInt(0),
    \\Demo\\majDemo_trimajInt(12),
    $caughtNan,
  ]);
}
`);
  assert.equal(out, JSON.stringify([10, 40, true, true, 77, 0, 0, 0, 12, true]));
});

test('BranchClean + non-callable return propagation: ADT-returning function with closure omits over-app', () => {
  const boxTy = new T.ADT('NonCallDemo.Box', [], []);
  const mkBox = new Tuple(
    'mkBox',
    new S.Typed(
      new T.Func([T.Int.value], boxTy),
      new S.Abs(
        [new Tuple(new Just('x'), 0)],
        new S.Typed(
          boxTy,
          new S.CtorSaturated(
            new T.Qualified(new Just('NonCallDemo'), 'Box'),
            T.ProductType.value,
            'Box',
            'Box',
            [
              new Tuple(
                'value0',
                new S.Abs(
                  [new Tuple(new Just('y'), 1)],
                  new S.Typed(
                    T.Int.value,
                    new S.PrimOp(
                      new S.Op2(
                        new S.OpIntNum(S.OpAdd.value),
                        new S.Local(new Just('x'), 0),
                        new S.Local(new Just('y'), 1),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  const php = renderModule(
    makeModule([{ recursive: false, bindings: [mkBox] }], {
      name: 'NonCallDemo',
      dataDecls: [
        { name: 'Box', vars: [], constructors: [{ name: 'Box', fields: [T.Any.value] }] },
      ],
    }),
  );

  assert.doesNotMatch(
    php,
    /array_slice/,
    'both ADT-returning outer fn and Int-returning inner closure omit over-application check',
  );
  const out = execPhpWithRuntime(
    php,
    `
$GLOBALS['Data_Unit_unit'] = null;
$b = \\NonCallDemo\\majNonmajCallmajDemo_mkmajBox(10);
echo ($b->value0)(5);
`,
  );
  assert.equal(out, '15');
});
