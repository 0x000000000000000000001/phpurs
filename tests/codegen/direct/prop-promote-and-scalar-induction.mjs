// Generalized regression tests for Wave 18 (PropPromote + ScalarInduction +
// BranchClean fallthrough-goto cleanup):
// - Clone peeling for TcoRecordOpt.InPlace loops (0-trip identity + N-trip caller immutability)
// - Single-object property register promotion (read-modify-write, unconditional write-only,
//   conditional write preserving initial value)
// - Soundness refusals: two-object aliasing, escaping bare object var, STArray indexing,
//   fallthrough loops without unconditional terminator
// - ScalarInduction closed-form lowering for ===, <=, <, >=, > exits; LinearAdd/Sub,
//   ArithSeries (even/odd trip counts), LastWrite; and exact fallback parity on 0-trip,
//   negative starts, float inputs, and 64-bit int overflow
// - End-to-end BranchClean -> PropPromote -> ScalarInduction composition.
// Run after npm run build.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import { buildClosedAdtMap } from '../../../output/Phpurs.PhpPass.BranchClean.TcoTemps/index.js';
import * as PropPromote from '../../../output/Phpurs.PhpPass.PropPromote/index.js';
import * as ScalarInduction from '../../../output/Phpurs.PhpPass.ScalarInduction/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const runPhp = (php, script) => {
  const code = `${withRuntime(php)}\nnamespace {\n${script}\n}\n`;
  const res = spawnSync('php', ['-d', 'xdebug.mode=off'], {
    input: code,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

const mkVar = (v) => new Ast.PhpVar(v);
const mkFile = (ns, decls) => ({
  namespace: [ns],
  rawDecls: [],
  decls,
  imports: [],
  arities: emptyMap,
});

const printFile = (file) => printPhpFile(false)('')(file.arities)(file);

test('PropPromote: clone peeling + property promotion + soundness refusals', () => {
  // 1. TcoRecordOpt.InPlace loop: clone peeled once, then ->a promoted to register.
  const recInc = new Ast.PhpPrivateFunction(
    'rec_inc',
    [
      { name: 'rec', type_: '' },
      { name: 'n', type_: '' },
    ],
    '',
    [
      new Ast.PhpAssign('__owned_0', new Ast.PhpBoolean(false)),
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpReturn(mkVar('rec'))],
        [],
      ),
      new Ast.PhpIf(
        new Ast.PhpUnaryOp('!', mkVar('__owned_0')),
        [
          new Ast.PhpAssign('obj', new Ast.PhpClone(mkVar('rec'))),
          new Ast.PhpAssign('__owned_0', new Ast.PhpBoolean(true)),
        ],
        [new Ast.PhpAssign('obj', mkVar('rec'))],
      ),
      new Ast.PhpAssignExpr(
        new Ast.PhpRecordAccess(mkVar('obj'), 'a'),
        new Ast.PhpBinOp('+', new Ast.PhpRecordAccess(mkVar('obj'), 'a'), new Ast.PhpInt(1)),
      ),
      new Ast.PhpAssign('rec', mkVar('obj')),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 2. Conditional write without prior read: must init from property so original value survives.
  const condWrite = new Ast.PhpPrivateFunction(
    'cond_write',
    [
      { name: 'ref', type_: '' },
      { name: 'n', type_: '' },
      { name: 'hit', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpReturn(mkVar('ref'))],
        [],
      ),
      new Ast.PhpIf(
        new Ast.PhpBinOp('===', mkVar('n'), mkVar('hit')),
        [
          new Ast.PhpAssignExpr(
            new Ast.PhpPropertyAccess(mkVar('ref'), 'value'),
            new Ast.PhpInt(99),
          ),
        ],
        [],
      ),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 3. Two-object aliasing refusal: r1 and r2 may be the same object.
  const twoObj = new Ast.PhpPrivateFunction(
    'two_obj',
    [
      { name: 'r1', type_: '' },
      { name: 'r2', type_: '' },
      { name: 'n', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpReturn(new Ast.PhpPropertyAccess(mkVar('r1'), 'value'))],
        [],
      ),
      new Ast.PhpAssignExpr(
        new Ast.PhpPropertyAccess(mkVar('r1'), 'value'),
        new Ast.PhpBinOp('+', new Ast.PhpPropertyAccess(mkVar('r2'), 'value'), new Ast.PhpInt(1)),
      ),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 4. Bare-object escape refusal: $snap = $r inside loop must see live updates.
  const escapeObj = new Ast.PhpPrivateFunction(
    'escape_obj',
    [
      { name: 'r', type_: '' },
      { name: 'n', type_: '' },
    ],
    '',
    [
      new Ast.PhpAssign('acc', new Ast.PhpInt(0)),
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpReturn(mkVar('acc'))],
        [],
      ),
      new Ast.PhpAssignExpr(new Ast.PhpPropertyAccess(mkVar('r'), 'value'), mkVar('n')),
      new Ast.PhpAssign('snap', new Ast.PhpClone(mkVar('r'))),
      new Ast.PhpAssign(
        'acc',
        new Ast.PhpBinOp('+', mkVar('acc'), new Ast.PhpPropertyAccess(mkVar('snap'), 'value')),
      ),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 5. STArray indexing refusal: $arr->value[$i] must NOT be promoted.
  const stArr = new Ast.PhpPrivateFunction(
    'st_arr_write',
    [
      { name: 'arr', type_: '' },
      { name: 'n', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpReturn(mkVar('arr'))],
        [],
      ),
      new Ast.PhpAssignExpr(
        new Ast.PhpArrayIndex(
          new Ast.PhpPropertyAccess(mkVar('arr'), 'value'),
          new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1)),
        ),
        mkVar('n'),
      ),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 6. Fallthrough loop refusal: conditional goto at bottom falls through to afterLoop.
  const fallthrough = new Ast.PhpPrivateFunction(
    'fallthrough_loop',
    [
      { name: 'ref', type_: '' },
      { name: 'n', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('===', mkVar('n'), new Ast.PhpInt(999)),
        [new Ast.PhpReturn(new Ast.PhpInt(-1))],
        [],
      ),
      new Ast.PhpAssignExpr(
        new Ast.PhpPropertyAccess(mkVar('ref'), 'value'),
        new Ast.PhpBinOp('+', new Ast.PhpPropertyAccess(mkVar('ref'), 'value'), new Ast.PhpInt(1)),
      ),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpIf(
        new Ast.PhpBinOp('>', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpGoto('tco_loop_0')],
        [],
      ),
      new Ast.PhpReturn(new Ast.PhpPropertyAccess(mkVar('ref'), 'value')),
    ],
  );

  const file = PropPromote.optimize(
    mkFile('PropTest', [
      { identifier: 'rec_inc', expression: recInc },
      { identifier: 'cond_write', expression: condWrite },
      { identifier: 'two_obj', expression: twoObj },
      { identifier: 'escape_obj', expression: escapeObj },
      { identifier: 'st_arr_write', expression: stArr },
      { identifier: 'fallthrough_loop', expression: fallthrough },
    ]),
  );
  const php = printFile(file);

  // Assertions on emitted structure:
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

  const out = runPhp(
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

test('ScalarInduction: exits, linear/series/last-write rules, and overflow/float/sign fallbacks', () => {
  // 1. Countdown <= 0 with linear add (+delta), linear sub (-1), arith series (+i), last write (i*3+1).
  const downLe = new Ast.PhpPrivateFunction(
    'down_le',
    [
      { name: 'n', type_: '' },
      { name: 'delta', type_: '' },
      { name: 'acc', type_: '' },
    ],
    '',
    [
      new Ast.PhpAssign('dec', new Ast.PhpInt(100)),
      new Ast.PhpAssign('ser', new Ast.PhpInt(0)),
      new Ast.PhpAssign('last', new Ast.PhpInt(-1)),
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [
          new Ast.PhpReturn(
            new Ast.PhpArray([mkVar('acc'), mkVar('dec'), mkVar('ser'), mkVar('last'), mkVar('n')]),
          ),
        ],
        [],
      ),
      new Ast.PhpAssign('acc', new Ast.PhpBinOp('+', mkVar('acc'), mkVar('delta'))),
      new Ast.PhpAssign('dec', new Ast.PhpBinOp('-', mkVar('dec'), new Ast.PhpInt(1))),
      new Ast.PhpAssign('ser', new Ast.PhpBinOp('+', mkVar('ser'), mkVar('n'))),
      new Ast.PhpAssign(
        'last',
        new Ast.PhpBinOp(
          '+',
          new Ast.PhpBinOp('*', mkVar('n'), new Ast.PhpInt(3)),
          new Ast.PhpInt(1),
        ),
      ),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 2. Countdown < bound (inclusive of bound).
  const downLt = new Ast.PhpPrivateFunction(
    'down_lt',
    [
      { name: 'n', type_: '' },
      { name: 'b', type_: '' },
    ],
    '',
    [
      new Ast.PhpAssign('sum', new Ast.PhpInt(0)),
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<', mkVar('n'), mkVar('b')),
        [new Ast.PhpReturn(new Ast.PhpArray([mkVar('sum'), mkVar('n')]))],
        [],
      ),
      new Ast.PhpAssign('sum', new Ast.PhpBinOp('+', mkVar('sum'), mkVar('n'))),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 3. Countup >= bound with subtraction series (acc - i).
  const upGe = new Ast.PhpPrivateFunction(
    'up_ge',
    [
      { name: 'i', type_: '' },
      { name: 'hi', type_: '' },
      { name: 'acc', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('>=', mkVar('i'), mkVar('hi')),
        [new Ast.PhpReturn(new Ast.PhpArray([mkVar('acc'), mkVar('i')]))],
        [],
      ),
      new Ast.PhpAssign('acc', new Ast.PhpBinOp('-', mkVar('acc'), mkVar('i'))),
      new Ast.PhpAssign('i', new Ast.PhpBinOp('+', mkVar('i'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 4. Countup > bound (inclusive) with === style exact equality also tested via up_eq.
  const upGt = new Ast.PhpPrivateFunction(
    'up_gt',
    [
      { name: 'i', type_: '' },
      { name: 'hi', type_: '' },
    ],
    '',
    [
      new Ast.PhpAssign('cnt', new Ast.PhpInt(0)),
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('>', mkVar('i'), mkVar('hi')),
        [new Ast.PhpReturn(new Ast.PhpArray([mkVar('cnt'), mkVar('i')]))],
        [],
      ),
      new Ast.PhpAssign('cnt', new Ast.PhpBinOp('+', mkVar('cnt'), new Ast.PhpInt(1))),
      new Ast.PhpAssign('i', new Ast.PhpBinOp('+', mkVar('i'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  // 5. Simple linear increment for PHP_INT_MAX overflow fallback check.
  const linearOv = new Ast.PhpPrivateFunction(
    'linear_ov',
    [
      { name: 'n', type_: '' },
      { name: 'acc', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('===', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpReturn(mkVar('acc'))],
        [],
      ),
      new Ast.PhpAssign('acc', new Ast.PhpBinOp('+', mkVar('acc'), new Ast.PhpInt(1))),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  const origFile = mkFile('SiOrig', [
    { identifier: 'down_le', expression: downLe },
    { identifier: 'down_lt', expression: downLt },
    { identifier: 'up_ge', expression: upGe },
    { identifier: 'up_gt', expression: upGt },
    { identifier: 'linear_ov', expression: linearOv },
  ]);
  const optFile = ScalarInduction.optimize(
    mkFile('SiOpt', [
      { identifier: 'down_le', expression: downLe },
      { identifier: 'down_lt', expression: downLt },
      { identifier: 'up_ge', expression: upGe },
      { identifier: 'up_gt', expression: upGt },
      { identifier: 'linear_ov', expression: linearOv },
    ]),
  );

  const phpOpt = printFile(optFile);
  assert.match(phpOpt, /\$__si_k_0/);

  const combined = `${printFile(origFile)}\n${phpOpt.replace(/^<\?php\s*/m, '')}`;
  const out = runPhp(
    combined,
    `
    $cases = [
      ['down_le', [0, 5, 10]],
      ['down_le', [-3, 5, 10]],
      ['down_le', [1, 7, 10]],
      ['down_le', [10, 7, 10]],
      ['down_le', [11, -3, 10]],
      ['down_le', [4.0, 2, 1]],
      ['down_lt', [0, 0]],
      ['down_lt', [5, 2]],
      ['down_lt', [1, 2]],
      ['up_ge', [0, 10, 100]],
      ['up_ge', [0, 11, 100]],
      ['up_ge', [-3, 4, 10]],
      ['up_ge', [5, 5, 10]],
      ['up_gt', [2, 2]],
      ['up_gt', [2, 6]],
      ['up_gt', [7, 6]],
      ['linear_ov', [5, PHP_INT_MAX]],
      ['linear_ov', [5, PHP_INT_MAX - 2]],
      ['linear_ov', [5, 10]],
    ];
    foreach ($cases as [$fn, $args]) {
      $a = ("\\\\SiOrig\\\\$fn")(...$args);
      $b = ("\\\\SiOpt\\\\$fn")(...$args);
      if ($a !== $b) {
        fwrite(STDERR, "Mismatch for $fn(" . json_encode($args) . "): orig=" . json_encode($a) . " opt=" . json_encode($b) . "\\n");
        exit(1);
      }
    }
    echo "ALL_MATCH";`,
  );
  assert.equal(out, 'ALL_MATCH');
});

test('Pipeline: BranchClean -> PropPromote -> ScalarInduction collapses STRef modify loop to O(1)', () => {
  // Unrolled STRef/EffectRef modify loop with redundant fallthrough goto before loop label.
  const refLoop = new Ast.PhpPrivateFunction(
    'ref_modify',
    [
      { name: 'ref', type_: '' },
      { name: 'n', type_: '' },
    ],
    '',
    [
      new Ast.PhpGoto('tco_eff_loop_0'),
      new Ast.PhpLabel('tco_eff_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [new Ast.PhpReturn(new Ast.PhpPropertyAccess(mkVar('ref'), 'value'))],
        [],
      ),
      new Ast.PhpAssignExpr(
        new Ast.PhpPropertyAccess(mkVar('ref'), 'value'),
        new Ast.PhpBinOp('+', new Ast.PhpPropertyAccess(mkVar('ref'), 'value'), new Ast.PhpInt(1)),
      ),
      new Ast.PhpAssign('n', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_eff_loop_0'),
    ],
  );

  const closedAdts = buildClosedAdtMap('PipeTest')('PipeTest_')([]);
  const f0 = mkFile('PipeTest', [{ identifier: 'ref_modify', expression: refLoop }]);
  const f1 = ScalarInduction.optimize(PropPromote.optimize(BranchClean.optimize(closedAdts)(f0)));
  const php = printFile(f1);

  assert.doesNotMatch(php, /goto tco_eff_loop_0;\s*tco_eff_loop_0:/);
  assert.match(php, /\$__pp_ref_value/);
  assert.match(php, /\$__si_k_0/);

  const out = runPhp(
    php,
    `
    $r0 = (object)['value' => 5];
    $v0 = \\PipeTest\\ref_modify($r0, 0);
    $r1 = (object)['value' => 5];
    $v1 = \\PipeTest\\ref_modify($r1, 1);
    $rBig = (object)['value' => 5];
    $vBig = \\PipeTest\\ref_modify($rBig, 1000000);
    echo json_encode([$v0, $r0->value, $v1, $r1->value, $vBig, $rBig->value]);`,
  );
  assert.equal(out, '[5,5,6,6,1000005,1000005]');
});
