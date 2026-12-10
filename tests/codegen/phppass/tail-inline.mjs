// Regression tests for Phpurs.PhpPass.TailInline (including post-BranchClean
// inlining paired with BranchClean.Refine).
import assert from 'node:assert/strict';
import test from 'node:test';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import * as TailInline from '../../../output/Phpurs.PhpPass.TailInline/index.js';
import { insert } from '../../../output/Data.Map/index.js';
import { ordString } from '../../../output/Data.Ord/index.js';
import { execPhpCode, stripPhpModuleWrapper, withRuntime } from '../fixtures/runtime.mjs';
import {
  Ast,
  v,
  int,
  str,
  bin,
  assign,
  assignExpr,
  ret,
  prop,
  instOf,
  newObj,
  if_,
  label,
  goto_,
  throw_,
  raw,
  globalVar,
  call,
  fn,
  uncurriedFn,
  emptyMap,
  makePhpFile,
  printPhp,
  closedAdtMap,
} from '../fixtures/php-ast-builders.mjs';

test('TailInline: evaluation order, scopes, joins, arities, PHP type checks, recursion, and budgets', () => {
  const box = (e) => newObj('\\Test\\Box', [e]);
  const callTest = (name, args) => call(globalVar('Test', name), args);
  const tick = (e) => call(raw('tick'), [e]);
  const testFn = (name, params, body, retType = '') => fn(`Test_${name}`, params, body, retType);

  const choose = testFn(
    'choose',
    ['a', 'b'],
    [
      assign('result', raw('null')),
      if_(bin('>', v('a'), int(0)), [
        assign('result', box(bin('+', v('a'), v('a')))),
        goto_('done'),
      ]),
      assign('result', v('b')),
      label('done'),
      ret(v('result')),
    ],
  );
  const run = testFn(
    'run',
    ['a'],
    [
      assign('__phpurs_inline_0_collision', int(9)),
      assignExpr(globalVar(null, 'saved'), new Ast.PhpFunction(['a'], [], '', [ret(v('a'))])),
      ret(callTest('choose', [tick(v('a')), box(tick(bin('+', v('a'), int(1))))])),
    ],
  );
  const partial = testFn('partial', ['a'], [ret(callTest('choose', [v('a')]))]);
  const factory = testFn('factory', ['a'], [ret(globalVar(null, 'adder'))]);
  const factoryCaller = testFn('factoryCaller', ['a'], [ret(callTest('factory', [v('a')]))]);
  const typed = testFn('typed', [{ name: 'a', type_: 'int' }], [ret(box(v('a')))]);
  const checkedReturn = testFn('checkedReturn', ['a'], [ret(v('a'))], 'int');
  const closure = testFn(
    'closure',
    ['a'],
    [ret(new Ast.PhpFunction(['a'], [{ name: 'x', type_: '' }], '', [ret(v('a'))]))],
  );
  const recursive = testFn('recursive', ['a'], [ret(callTest('recursive', [v('a')]))]);
  const big = testFn(
    'big',
    ['a'],
    [
      ...Array.from({ length: TailInline.bodyBudget + 1 }, (_, n) => assign('x', int(n))),
      ret(v('a')),
    ],
  );
  const fallthrough = testFn('fallthrough', ['a'], [if_(v('a'), [ret(int(1))])]);
  const freeLocal = testFn('freeLocal', ['a'], [ret(v('unbound'))]);
  const skipped = [typed, checkedReturn, closure, recursive, big, fallthrough, freeLocal];
  const laterTyped = testFn('laterTyped', ['a', { name: 'b', type_: 'int' }], [ret(v('b'))]);
  const laterTypedCaller = testFn(
    'laterTypedCaller',
    ['a'],
    [ret(callTest('laterTyped', [v('a'), str('9')]))],
  );
  const overapplied = testFn('overapplied', ['a'], [ret(callTest('factory', [v('a'), int(5)]))]);
  const observableJoin = testFn(
    'observableJoin',
    ['a'],
    [
      assign('result', raw('null')),
      assignExpr(
        globalVar(null, 'observed'),
        new Ast.PhpFunction(['&result'], [], '', [ret(v('result'))]),
      ),
      if_(v('a'), [assign('result', int(42)), goto_('done')]),
      ret(callTest('choose', [int(2), box(int(0))])),
      label('done'),
      ret(v('result')),
    ],
  );
  const callers = skipped.map((d) =>
    testFn(
      d.identifier.slice(5) + 'Caller',
      ['a'],
      [ret(callTest(d.identifier.slice(5), [v('a')]))],
    ),
  );
  const guard = testFn(
    'guard',
    ['a', 'b'],
    [if_(bin('===', v('a'), int(0)), [throw_(str('guard failed'))]), ret(v('b'))],
  );
  const guardCaller = testFn(
    'guardCaller',
    ['a'],
    [ret(callTest('guard', [tick(v('a')), tick(bin('+', v('a'), int(1)))]))],
  );
  const decls = [
    choose,
    run,
    partial,
    factory,
    factoryCaller,
    laterTyped,
    laterTypedCaller,
    overapplied,
    observableJoin,
    guard,
    guardCaller,
    ...skipped,
    ...callers,
  ];
  let arities = emptyMap;
  for (const d of decls) {
    arities = insert(ordString)(d.identifier)(d.expression.value1.length)(arities);
  }
  const file = makePhpFile('Test', decls, {
    arities,
    rawDecls: [
      'final class Box { public function __construct(public $value) {} }',
      "function tick($n) { $GLOBALS['events'][] = $n; return $n; }",
      "$GLOBALS['adder'] = function($n) { return $n + 10; };",
    ],
  });
  const optimized = TailInline.optimize(file);
  const get = (f, name) => f.decls.find((d) => d.identifier === `Test_${name}`).expression;

  assert.notDeepEqual(
    get(optimized, 'run'),
    get(file, 'run'),
    'saturated terminal call must be inlined',
  );
  assert.deepEqual(get(optimized, 'choose'), choose.expression, 'public target stays intact');
  assert.deepEqual(
    get(optimized, 'partial'),
    partial.expression,
    'partial application stays on its wrapper',
  );
  for (const d of callers) {
    assert.deepEqual(get(optimized, d.identifier.slice(5)), d.expression, d.identifier);
  }
  assert.notDeepEqual(
    get(optimized, 'laterTypedCaller'),
    laterTypedCaller.expression,
    'only actual emitted PHP checks block inlining',
  );
  assert.notDeepEqual(get(optimized, 'observableJoin'), observableJoin.expression);
  assert.notDeepEqual(get(optimized, 'guardCaller'), guardCaller.expression);
  assert.deepEqual(
    get(optimized, 'overapplied'),
    overapplied.expression,
    'overapplied target call stays intact',
  );
  const printed = printPhp(optimized, arities);
  assert.match(printed, /__phpurs_inline_1_/, 'prefix must avoid existing caller locals');

  function execute(f) {
    const source =
      printPhp(f, arities) +
      `
set_error_handler(function($level, $message, $file, $line) { throw new \\ErrorException($message, 0, $level, $file, $line); });
$GLOBALS['events'] = [];
$positive = $GLOBALS['Test_run'](4)->value;
$captured = $GLOBALS['saved']();
$negative = $GLOBALS['Test_run'](-2)->value;
$partial = $GLOBALS['Test_partial'](3);
$values = [$positive, $captured, $negative, $GLOBALS['events'], $partial(new Box(0))->value,
 $GLOBALS['Test_factoryCaller'](0, 5), $GLOBALS['Test_typedCaller']('7')->value,
 $GLOBALS['Test_checkedReturnCaller']('8'), $GLOBALS['Test_laterTypedCaller'](0),
 $GLOBALS['Test_overapplied'](0), $GLOBALS['Test_observableJoin'](true), $GLOBALS['observed'](),
 $GLOBALS['Test_observableJoin'](false)->value, $GLOBALS['observed']()];
$GLOBALS['events'] = [];
try { $GLOBALS['Test_guardCaller'](0); } catch (\\Exception $error) { $values[] = $error->getMessage(); }
$values[] = $GLOBALS['events'];
echo json_encode($values, JSON_THROW_ON_ERROR);`;
    return JSON.parse(execPhpCode(withRuntime(source)));
  }

  assert.deepEqual(execute(file), [
    8,
    4,
    -1,
    [4, 5, -2, -1],
    6,
    15,
    7,
    8,
    '9',
    15,
    42,
    42,
    4,
    null,
    'guard failed',
    [0, 1],
  ]);
  assert.deepEqual(execute(optimized), execute(file));

  const many = testFn(
    'many',
    ['a'],
    [
      ...Array.from({ length: TailInline.callerBudget }, (_, n) =>
        if_(bin('===', v('a'), int(n)), [ret(callTest('choose', [v('a'), box(int(0))]))]),
      ),
      ret(callTest('choose', [v('a'), box(int(0))])),
    ],
  );
  const bounded = TailInline.optimize({ ...file, decls: [choose, many] });
  const last = get(bounded, 'many').value3.at(-1);
  assert.deepEqual(
    last,
    many.expression.value3.at(-1),
    'budget exhaustion must leave calls intact',
  );
});

test('TailInline (PhpUncurriedFunction) + BranchClean.Refine: inlines leaf Fn2 and prunes known instanceof', () => {
  const mkNodeDecl = uncurriedFn(
    'Demo_mkNode',
    ['l', 'r'],
    [
      if_(instOf(v('l'), '\\Demo\\Node'), [
        if_(instOf(v('r'), '\\Demo\\Node'), [
          ret(bin('+', prop(v('l'), 'value0'), prop(v('r'), 'value0'))),
        ]),
        if_(instOf(v('r'), '\\Demo\\Leaf'), [ret(prop(v('l'), 'value0'))]),
        throw_(str('Failed')),
      ]),
      if_(instOf(v('l'), '\\Demo\\Leaf'), [ret(int(0))]),
      throw_(str('Failed')),
    ],
  );
  const combineDecl = uncurriedFn(
    'Demo_combine',
    ['a', 'b'],
    [
      if_(instOf(v('a'), '\\Demo\\Node'), [
        if_(instOf(v('b'), '\\Demo\\Node'), [
          ret(call(globalVar('Demo', 'mkNode'), [v('a'), v('b')])),
        ]),
        if_(instOf(v('b'), '\\Demo\\Leaf'), [
          ret(call(globalVar('Demo', 'mkNode'), [v('a'), v('b')])),
        ]),
        throw_(str('Failed')),
      ]),
      ret(int(-1)),
    ],
  );

  const closedAdts = closedAdtMap([['\\Demo\\Node', '\\Demo\\Leaf']]);
  const file = makePhpFile('Demo', [mkNodeDecl, combineDecl]);
  const cleaned = BranchClean.optimize(closedAdts)(TailInline.optimize(file));
  const php = printPhp(cleaned);
  const combineSlice = php.slice(php.indexOf('function majDemo_combine'));
  assert.doesNotMatch(combineSlice, /majDemo_mkmajNode/, 'expected uncurried mkNode tail-inlined');
  const instanceofCount = (combineSlice.match(/instanceof/g) || []).length;
  assert.equal(instanceofCount, 3, 'expected all redundant inlined instanceof checks pruned');

  const out = execPhpCode(`<?php
namespace Demo {
  final class Leaf { public static $instance; }
  Leaf::$instance = new Leaf();
  final class Node { public function __construct(public $value0) {} }
  ${stripPhpModuleWrapper(php)}
}
namespace {
  $n1 = new \\Demo\\Node(10);
  $n2 = new \\Demo\\Node(25);
  $lf = \\Demo\\Leaf::$instance;
  echo json_encode([
    \\Demo\\majDemo_combine($n1, $n2),
    \\Demo\\majDemo_combine($n1, $lf),
    \\Demo\\majDemo_combine($lf, $n2),
  ]);
}
`);
  assert.deepEqual(JSON.parse(out), [35, 10, -1]);
});

test('TailInline.optimizePostClean + BranchClean.Refine: refines closed complement without bloating cold nested calls', () => {
  const nodeCls = '\\Demo\\Demo_Node';
  const leafCls = '\\Demo\\Demo_Leaf';
  const closedAdts = closedAdtMap([[nodeCls, leafCls]]);

  const mkNode = uncurriedFn(
    'Demo_mkNode',
    ['k', 'l', 'r'],
    [
      if_(instOf(v('l'), nodeCls), [
        if_(instOf(v('r'), nodeCls), [ret(newObj(nodeCls, [int(2), v('k')]))]),
        ret(newObj(nodeCls, [int(1), v('k')])),
      ]),
      ret(newObj(nodeCls, [int(0), v('k')])),
    ],
  );

  const bal = uncurriedFn(
    'Demo_bal',
    ['k', 'l', 'r'],
    [
      if_(instOf(v('l'), nodeCls), [
        if_(instOf(v('r'), nodeCls), [
          if_(bin('>', v('k'), int(100)), [
            ret(
              call(globalVar('Demo', 'mkNode'), [
                v('k'),
                call(globalVar('Demo', 'mkNode'), [v('k'), v('l'), v('r')]),
                v('r'),
              ]),
            ),
          ]),
          ret(call(globalVar('Demo', 'mkNode'), [v('k'), v('l'), v('r')])),
        ]),
        ret(call(globalVar('Demo', 'mkNode'), [v('k'), v('l'), v('r')])),
      ]),
      ret(newObj(nodeCls, [int(0), v('k')])),
    ],
  );

  const post = BranchClean.optimize(closedAdts)(
    TailInline.optimizePostClean(makePhpFile('Demo', [mkNode, bal])),
  );
  const php = printPhp(post);
  const balSlice = php.slice(php.indexOf('// Demo_bal'));
  assert.match(
    balSlice,
    /new \\Demo\\Demo_Node\(2,/,
    'expected Node+Node balanced path refined to 1 line',
  );
  assert.match(
    balSlice,
    /new \\Demo\\Demo_Node\(1,/,
    'expected Node+Leaf fallthrough path refined to 1 line',
  );
  assert.match(balSlice, /Demo_mkNode/, 'expected nested-call cold arm NOT bloated');
});

test('TailInline: admits Failed pattern match PhpRaw and eliminates param copy slots post-clean', () => {
  const leafCls = '\\Demo\\Demo_Leaf';
  const nodeCls = '\\Demo\\Demo_Node';
  const fpmThrow = throw_(raw('"Failed pattern match at " . __FILE__ . ":" . __LINE__'));

  const mkDecl = uncurriedFn(
    'Demo_mk',
    ['k', 'l', 'r'],
    [
      if_(instOf(v('l'), nodeCls), [
        if_(instOf(v('r'), nodeCls), [
          ret(newObj(nodeCls, [bin('+', int(1), prop(v('l'), 'value0')), v('k')])),
        ]),
        if_(instOf(v('r'), leafCls), [ret(newObj(nodeCls, [int(1), v('k')]))]),
        fpmThrow,
      ]),
      fpmThrow,
    ],
  );

  const balDecl = uncurriedFn(
    'Demo_bal',
    ['k', 'l', 'r'],
    [
      if_(instOf(v('l'), nodeCls), [
        if_(instOf(v('r'), nodeCls), [
          ret(call(globalVar('Demo', 'mk'), [v('k'), v('l'), v('r')])),
        ]),
        ret(call(globalVar('Demo', 'mk'), [v('k'), v('l'), v('r')])),
      ]),
      fpmThrow,
    ],
  );

  const closedAdts = closedAdtMap([[leafCls, nodeCls]]);
  const file = makePhpFile('Demo', [mkDecl, balDecl]);
  const postTail = TailInline.optimizePostClean(BranchClean.optimize(closedAdts)(file));
  const refined = BranchClean.optimize(closedAdts)(postTail);
  const php = printPhp(refined);
  const balSection = php.slice(php.indexOf('// Demo_bal'));

  assert.doesNotMatch(
    balSection,
    /majDemo_mk/,
    'leaf helper with Failed pattern match PhpRaw is tail-inlined',
  );
  assert.doesNotMatch(
    balSection,
    /__phpurs_inline_/,
    'unassigned PhpVar params incur zero local copy slots',
  );
  assert.match(balSection, /new \\Demo\\Demo_Node\(\(1 \+ \(\$l\)->\{'value0'\}\), \$k\)/);

  const out = execPhpCode(`<?php
namespace Demo {
class Demo_Leaf { public static $instance; }
Demo_Leaf::$instance = new Demo_Leaf();
class Demo_Node { public function __construct(public $value0, public $value1) {} }
${stripPhpModuleWrapper(php)}
$n = new Demo_Node(4, 10);
$r1 = majDemo_bal(99, $n, $n);
$r2 = majDemo_bal(77, $n, Demo_Leaf::$instance);
$threw = false;
try { majDemo_bal(1, $n, (object)[]); } catch (\\Exception $e) { $threw = str_contains($e->getMessage(), 'Failed pattern match'); }
echo json_encode([$r1->value0, $r1->value1, $r2->value0, $r2->value1, $threw]);
}
`);
  assert.deepEqual(JSON.parse(out), [5, 99, 1, 77, true]);
});
