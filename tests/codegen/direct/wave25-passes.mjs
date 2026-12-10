// Generalized regression tests for Wave 25 passes:
// 1. Wave 25A: BranchClean.CopyCompact dead __tco_var_* round-trip removal + terminal pure copy compaction
// 2. Wave 25B: BranchClean.TcoTemps PhpMatch purity + 1-arm match statement lowering (identity & self-assign)
// 3. Wave 25C: PropPromote.LicmAdt 0-trip-safe guarded ADT property hoisting in BST/TCO loops
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import * as PropPromote from '../../../output/Phpurs.PhpPass.PropPromote/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';

const runRawPhp = (code) => {
  const res = spawnSync('php', ['-d', 'xdebug.mode=off', '-d', 'opcache.enable_cli=0'], {
    input: code,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

const makeFile = (ns, decls) => ({
  namespace: ns,
  rawDecls: [],
  decls,
  imports: [],
  arities: emptyMap,
});

const printFile = (file) => printPhpFile(false)('')(emptyMap)(file);

test('Wave 25A: CopyCompact removes dead __tco_var_ round-trips and compacts single-use terminal copies', () => {
  const nodeCls = '\\Demo\\Demo_Node';
  const f1 = {
    identifier: 'Demo_deadTco',
    expression: new Ast.PhpNativeFunction(
      'Demo_deadTco',
      [
        { name: 'a', type_: '' },
        { name: 'b', type_: '' },
      ],
      '',
      [
        new Ast.PhpAssign('__tco_var_Demo_deadTco_a', new Ast.PhpVar('a')),
        new Ast.PhpAssign('__tco_var_Demo_deadTco_b', new Ast.PhpVar('b')),
        new Ast.PhpLabel('tco_loop_Demo_deadTco'),
        new Ast.PhpAssign('a', new Ast.PhpVar('__tco_var_Demo_deadTco_a')),
        new Ast.PhpAssign('b', new Ast.PhpVar('__tco_var_Demo_deadTco_b')),
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('a'), nodeCls),
          [
            new Ast.PhpAssign('s1', new Ast.PhpPropertyAccess(new Ast.PhpVar('a'), 'value0')),
            new Ast.PhpAssign('s2', new Ast.PhpVar('b')),
            new Ast.PhpReturn(
              new Ast.PhpNew(nodeCls, [new Ast.PhpVar('s1'), new Ast.PhpVar('s2')]),
            ),
          ],
          [],
        ),
        new Ast.PhpThrow(new Ast.PhpRaw('"Failed pattern match at " . __FILE__ . ":" . __LINE__')),
      ],
    ),
  };

  // Multi-use CSE local must NOT be duplicated, and &-reference out-params must NOT be dropped.
  const f2 = {
    identifier: 'Demo_keepCse',
    expression: new Ast.PhpNativeFunction('Demo_keepCse', [{ name: 'x', type_: '' }], '', [
      new Ast.PhpAssign('shared', new Ast.PhpPropertyAccess(new Ast.PhpVar('x'), 'value0')),
      new Ast.PhpAssign('c1', new Ast.PhpVar('shared')),
      new Ast.PhpAssign('c2', new Ast.PhpVar('shared')),
      new Ast.PhpReturn(new Ast.PhpNew(nodeCls, [new Ast.PhpVar('c1'), new Ast.PhpVar('c2')])),
    ]),
  };

  const f3 = {
    identifier: 'Demo_outParam',
    expression: new Ast.PhpPrivateFunction(
      'Demo_outParam',
      [
        { name: 'x', type_: '' },
        { name: 'ro', type_: '&' },
      ],
      '',
      [new Ast.PhpAssign('ro', new Ast.PhpVar('x')), new Ast.PhpReturn(new Ast.PhpInt(1))],
    ),
  };

  const php = printFile(BranchClean.optimize(emptyMap)(makeFile(['Demo'], [f1, f2, f3])));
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

  const bodyOnly = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace\s+[^;]+;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/gm, '');
  const out = runRawPhp(`<?php
namespace Demo {
class Demo_Node { public function __construct(public $value0, public $value1) {} }
${bodyOnly}
$a = new Demo_Node(7, 8);
$r1 = majDemo_deadmajTco($a, 99);
$r2 = majDemo_keepmajCse($a);
echo json_encode([$r1->value0, $r1->value1, $r2->value0, $r2->value1]);
}
`);
  assert.deepEqual(JSON.parse(out), [7, 99, 7, 7]);
});

test('Wave 25B: TcoTemps schedules pure PhpMatch and CopyCompact lowers 1-arm match statements', () => {
  const loopDecl = {
    identifier: 'Demo_scan',
    expression: new Ast.PhpNativeFunction(
      'Demo_scan',
      [
        { name: 'src', type_: '' },
        { name: 'size', type_: '' },
        { name: 'rem', type_: '' },
        { name: 'idx', type_: '' },
        { name: 'sum', type_: '' },
        { name: 'hits', type_: '' },
      ],
      '',
      [
        new Ast.PhpLabel('tco_loop_Demo_scan'),
        new Ast.PhpIf(
          new Ast.PhpBinOp('===', new Ast.PhpVar('rem'), new Ast.PhpInt(0)),
          [new Ast.PhpReturn(new Ast.PhpBinOp('+', new Ast.PhpVar('sum'), new Ast.PhpVar('hits')))],
          [],
        ),
        new Ast.PhpAssign(
          '__tco_0',
          new Ast.PhpBinOp('-', new Ast.PhpVar('rem'), new Ast.PhpInt(1)),
        ),
        new Ast.PhpAssign(
          '__tco_1',
          new Ast.PhpMatch(
            new Ast.PhpBinOp('+', new Ast.PhpVar('idx'), new Ast.PhpInt(1)),
            [{ val: new Ast.PhpVar('size'), body: new Ast.PhpInt(0) }],
            new Ast.PhpBinOp('+', new Ast.PhpVar('idx'), new Ast.PhpInt(1)),
          ),
        ),
        new Ast.PhpAssign(
          '__tco_2',
          new Ast.PhpBinOp(
            '+',
            new Ast.PhpVar('sum'),
            new Ast.PhpArrayIndex(new Ast.PhpVar('src'), new Ast.PhpVar('idx')),
          ),
        ),
        new Ast.PhpAssign(
          '__tco_3',
          new Ast.PhpMatch(
            new Ast.PhpBinOp('%', new Ast.PhpVar('rem'), new Ast.PhpInt(2)),
            [
              {
                val: new Ast.PhpInt(0),
                body: new Ast.PhpBinOp('+', new Ast.PhpVar('hits'), new Ast.PhpInt(10)),
              },
            ],
            new Ast.PhpVar('hits'),
          ),
        ),
        new Ast.PhpAssign('rem', new Ast.PhpVar('__tco_0')),
        new Ast.PhpAssign('idx', new Ast.PhpVar('__tco_1')),
        new Ast.PhpAssign('sum', new Ast.PhpVar('__tco_2')),
        new Ast.PhpAssign('hits', new Ast.PhpVar('__tco_3')),
        new Ast.PhpGoto('tco_loop_Demo_scan'),
      ],
    ),
  };

  const php = printFile(BranchClean.optimize(emptyMap)(makeFile(['Demo'], [loopDecl])));
  assert.doesNotMatch(php, /__tco_/, 'TcoTemps schedules pure PhpMatch without temps');
  assert.doesNotMatch(
    php,
    /match \(/,
    'both identity-default and self-assign 1-arm matches lowered to if',
  );
  assert.match(php, /if \(\(\$idx === \$size\)\)/);

  const bodyOnly = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace\s+[^;]+;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/gm, '');
  const out = runRawPhp(`<?php
namespace Demo {
${bodyOnly}
echo majDemo_scan([1, 2, 3], 3, 5, 0, 0, 0);
}
`);
  // idx: 0,1,2,0,1 -> sum=1+2+3+1+2=9; rem: 5,4,3,2,1 (2 even values) -> hits=20; total=29
  assert.equal(out, '29');
});

test('Wave 25C: PropPromote.LicmAdt hoists depth 1..2 invariant ADT field paths with 0-trip guard', () => {
  const nodeCls = '\\Demo\\Demo_Node';
  const leafCls = '\\Demo\\Demo_Leaf';

  const lookupDecl = {
    identifier: 'Demo_bst',
    expression: new Ast.PhpPrivateFunction(
      'Demo_bst',
      [
        { name: 'wrap', type_: '' },
        { name: 'm', type_: '' },
      ],
      '',
      [
        new Ast.PhpLabel('tco_loop_Demo_bst'),
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('m'), nodeCls),
          [
            new Ast.PhpAssign(
              'k',
              new Ast.PhpPropertyAccess(
                new Ast.PhpPropertyAccess(new Ast.PhpVar('wrap'), 'value0'),
                'value0',
              ),
            ),
            new Ast.PhpAssign('nk', new Ast.PhpPropertyAccess(new Ast.PhpVar('m'), 'value0')),
            new Ast.PhpIf(
              new Ast.PhpBinOp('<', new Ast.PhpVar('k'), new Ast.PhpVar('nk')),
              [
                new Ast.PhpAssign('m', new Ast.PhpPropertyAccess(new Ast.PhpVar('m'), 'value1')),
                new Ast.PhpGoto('tco_loop_Demo_bst'),
              ],
              [],
            ),
            new Ast.PhpIf(
              new Ast.PhpBinOp('>', new Ast.PhpVar('k'), new Ast.PhpVar('nk')),
              [
                new Ast.PhpAssign('m', new Ast.PhpPropertyAccess(new Ast.PhpVar('m'), 'value2')),
                new Ast.PhpGoto('tco_loop_Demo_bst'),
              ],
              [],
            ),
            new Ast.PhpReturn(new Ast.PhpBoolean(true)),
          ],
          [],
        ),
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('m'), leafCls),
          [new Ast.PhpReturn(new Ast.PhpBoolean(false))],
          [],
        ),
        new Ast.PhpThrow(new Ast.PhpString('fail')),
      ],
    ),
  };

  const php = printFile(PropPromote.optimize(makeFile(['Demo'], [lookupDecl])));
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

  const bodyOnly = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace\s+[^;]+;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/gm, '');
  const out = runRawPhp(`<?php
namespace Demo {
class Demo_Leaf { public static $instance; }
Demo_Leaf::$instance = new Demo_Leaf();
class Demo_Node { public function __construct(public $value0, public $value1, public $value2) {} }
${bodyOnly}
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
