// Regression tests for BranchClean.Refine, BranchClean.TcoTemps, BranchClean.SnocCow,
// and BranchClean.CopyCompact:
// - Path-sensitive closed-ADT refinement invalidation on variable reassignment
// - TcoTemps pure-prefix scheduling and SnocCow COW append (refusing &-ref params)
// - CopyCompact dead __tco_var_* round-trip removal, single-use terminal copy compaction,
//   multi-use CSE preservation, and &-ref out-param preservation
// - TcoTemps pure PhpMatch scheduling and CopyCompact 1-arm match lowering.
import assert from 'node:assert/strict';
import test from 'node:test';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import { execPhpCode, stripPhpModuleWrapper } from '../fixtures/runtime.mjs';
import {
  Ast,
  v,
  int,
  str,
  bin,
  assign,
  ret,
  prop,
  idx,
  instOf,
  newObj,
  if_,
  label,
  goto_,
  throw_,
  raw,
  namedCall,
  globalVar,
  call,
  fn,
  privFn,
  emptyMap,
  makePhpFile,
  printPhp,
  closedAdtMap,
} from '../fixtures/php-ast-builders.mjs';

test('BranchClean.Refine: invalidates narrowed ADT class on variable reassignment', () => {
  const invalidateDecl = fn(
    'Demo_rebind',
    ['x', 'y'],
    [
      if_(instOf(v('x'), '\\Demo\\Node'), [
        assign('x', v('y')),
        if_(instOf(v('x'), '\\Demo\\Leaf'), [ret(int(99))]),
        ret(prop(v('x'), 'value0')),
      ]),
      ret(int(0)),
    ],
  );
  const closedAdts = closedAdtMap([['\\Demo\\Node', '\\Demo\\Leaf']]);
  const php = printPhp(BranchClean.optimize(closedAdts)(makePhpFile('Demo', [invalidateDecl])));
  assert.match(php, /instanceof \\Demo\\Leaf/, 'reassigned var must retain Leaf instanceof check');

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
    \\Demo\\majDemo_rebind($n1, $lf),
    \\Demo\\majDemo_rebind($n1, $n2),
  ]);
}
`);
  assert.deepEqual(JSON.parse(out), [99, 25]);
});

test('BranchClean.TcoTemps & SnocCow: pure-prefix scheduling and COW append (refusing &-ref params)', () => {
  const snocCall = (arr, elem) => call(globalVar(['Data', 'Array'], 'snoc'), [arr, elem]);

  const loopDecl = fn(
    'Demo_splitPush',
    ['n', 'cur', 'acc'],
    [
      label('tco_loop_Demo_splitPush'),
      if_(bin('<=', v('n'), int(0)), [ret(snocCall(v('acc'), v('cur')))]),
      assign('__tco_0', bin('-', v('n'), int(1))),
      assign('__tco_1', str('x')),
      assign('__tco_2', snocCall(v('acc'), v('cur'))),
      assign('n', v('__tco_0')),
      assign('cur', v('__tco_1')),
      assign('acc', v('__tco_2')),
      goto_('tco_loop_Demo_splitPush'),
    ],
  );

  const selfReadDecl = fn(
    'Demo_pushLen',
    ['xs'],
    [assign('xs', snocCall(v('xs'), namedCall('\\count', [v('xs')]))), ret(v('xs'))],
  );

  const refDecl = privFn(
    'Demo_refSkip',
    [{ name: 'xs', type_: '&' }],
    [assign('xs', snocCall(v('xs'), int(1))), ret(v('xs'))],
  );

  const php = printPhp(
    BranchClean.optimize(emptyMap)(makePhpFile('Demo', [loopDecl, selfReadDecl, refDecl])),
  );
  const splitSec = php.slice(php.indexOf('// Demo_splitPush'), php.indexOf('// Demo_pushLen'));
  assert.doesNotMatch(splitSec, /__tco_/, 'TcoTemps schedules pure-prefixed snoc without temps');
  assert.doesNotMatch(
    splitSec,
    /snoc/,
    'SnocCow lowers both TCO update and tail return to $acc[] = ...',
  );
  assert.match(splitSec, /\$acc\[\] = \$cur;/);
  const refSec = php.slice(php.indexOf('// Demo_refSkip'));
  assert.match(refSec, /snoc/, 'SnocCow refuses &-reference parameter');

  const out = execPhpCode(`<?php
namespace Data\\Array {
  function majData_majArray_snoc__phpurs_exact($a, $x) { $a[] = $x; return $a; }
  function majData_majArray_snoc($a, $x = null) { return majData_majArray_snoc__phpurs_exact($a, $x); }
  $GLOBALS['Data_Array_snoc'] = majData_majArray_snoc(...);
}
namespace Demo {
${stripPhpModuleWrapper(php)}
$orig = ['init'];
$res = majDemo_splitmajPush(2, 'a', $orig);
$lenRes = majDemo_pushmajLen($orig);
echo json_encode([$orig, $res, $lenRes]);
}
`);
  assert.deepEqual(JSON.parse(out), [['init'], ['init', 'a', 'x', 'x'], ['init', 1]]);
});

test('BranchClean.CopyCompact: removes dead __tco_var_ round-trips and compacts single-use terminal copies', () => {
  const nodeCls = '\\Demo\\Demo_Node';
  const f1 = fn(
    'Demo_deadTco',
    ['a', 'b'],
    [
      assign('__tco_var_Demo_deadTco_a', v('a')),
      assign('__tco_var_Demo_deadTco_b', v('b')),
      label('tco_loop_Demo_deadTco'),
      assign('a', v('__tco_var_Demo_deadTco_a')),
      assign('b', v('__tco_var_Demo_deadTco_b')),
      if_(instOf(v('a'), nodeCls), [
        assign('s1', prop(v('a'), 'value0')),
        assign('s2', v('b')),
        ret(newObj(nodeCls, [v('s1'), v('s2')])),
      ]),
      throw_(raw('"Failed pattern match at " . __FILE__ . ":" . __LINE__')),
    ],
  );

  // Multi-use CSE local must NOT be duplicated, and &-reference out-params must NOT be dropped.
  const f2 = fn(
    'Demo_keepCse',
    ['x'],
    [
      assign('shared', prop(v('x'), 'value0')),
      assign('c1', v('shared')),
      assign('c2', v('shared')),
      ret(newObj(nodeCls, [v('c1'), v('c2')])),
    ],
  );

  const f3 = privFn(
    'Demo_outParam',
    ['x', { name: 'ro', type_: '&' }],
    [assign('ro', v('x')), ret(int(1))],
  );

  const php = printPhp(BranchClean.optimize(emptyMap)(makePhpFile('Demo', [f1, f2, f3])));
  const s1 = php.slice(php.indexOf('// Demo_deadTco'), php.indexOf('// Demo_keepCse'));
  const s2 = php.slice(php.indexOf('// Demo_keepCse'), php.indexOf('// Demo_outParam'));
  const s3 = php.slice(php.indexOf('// Demo_outParam'));

  assert.doesNotMatch(
    s1,
    /__tco_var_/,
    'dead __tco_var_ round-trip removed even when followed by Failed pattern match PhpRaw',
  );
  assert.match(s3, /\$ro = \$x;/, 'by-reference out-parameter write preserved before return');
  assert.doesNotMatch(s1, /\$s1|\$s2/, 'single-use pure copies compacted into return');
  assert.match(s1, /return new \\Demo\\Demo_Node\(\(\$a\)->\{'value0'\}, \$b\);/);
  assert.match(s2, /\$shared = \(\$x\)->\{'value0'\};/, 'multi-use property CSE preserved');
  assert.doesNotMatch(s2, /\$c1|\$c2/, 'intermediate single-use aliases removed');

  const out = execPhpCode(`<?php
namespace Demo {
class Demo_Node { public function __construct(public $value0, public $value1) {} }
${stripPhpModuleWrapper(php)}
$a = new Demo_Node(7, 8);
$r1 = majDemo_deadmajTco($a, 99);
$r2 = majDemo_keepmajCse($a);
echo json_encode([$r1->value0, $r1->value1, $r2->value0, $r2->value1]);
}
`);
  assert.deepEqual(JSON.parse(out), [7, 99, 7, 7]);
});

test('BranchClean.TcoTemps & CopyCompact: schedules pure PhpMatch and lowers 1-arm match statements', () => {
  const loopDecl = fn(
    'Demo_scan',
    ['src', 'size', 'rem', 'idx', 'sum', 'hits'],
    [
      label('tco_loop_Demo_scan'),
      if_(bin('===', v('rem'), int(0)), [ret(bin('+', v('sum'), v('hits')))]),
      assign('__tco_0', bin('-', v('rem'), int(1))),
      assign(
        '__tco_1',
        new Ast.PhpMatch(
          bin('+', v('idx'), int(1)),
          [{ val: v('size'), body: int(0) }],
          bin('+', v('idx'), int(1)),
        ),
      ),
      assign('__tco_2', bin('+', v('sum'), idx(v('src'), v('idx')))),
      assign(
        '__tco_3',
        new Ast.PhpMatch(
          bin('%', v('rem'), int(2)),
          [{ val: int(0), body: bin('+', v('hits'), int(10)) }],
          v('hits'),
        ),
      ),
      assign('rem', v('__tco_0')),
      assign('idx', v('__tco_1')),
      assign('sum', v('__tco_2')),
      assign('hits', v('__tco_3')),
      goto_('tco_loop_Demo_scan'),
    ],
  );

  const php = printPhp(BranchClean.optimize(emptyMap)(makePhpFile('Demo', [loopDecl])));
  assert.doesNotMatch(php, /__tco_/, 'TcoTemps schedules pure PhpMatch without temps');
  assert.doesNotMatch(
    php,
    /match \(/,
    'both identity-default and self-assign 1-arm matches lowered to if',
  );
  assert.match(php, /if \(\(\$idx === \$size\)\)/);

  const out = execPhpCode(`<?php
namespace Demo {
${stripPhpModuleWrapper(php)}
echo majDemo_scan([1, 2, 3], 3, 5, 0, 0, 0);
}
`);
  assert.equal(out, '29');
});
