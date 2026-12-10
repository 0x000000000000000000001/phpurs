// Generalized regression tests for Wave 17 (BranchClean + non-callable closure
// return propagation):
// - Dead code after goto/return/throw, unused label removal
// - Tail-branch slot lowering into direct return (with fallthrough refusal)
// - Simple non-tail branch folding into ternary
// - Mutually-exclusive closed-ADT hot-arm reordering (preserving exact
//   Failed pattern match failure on untyped PHP/FFI values)
// - Acyclic TCO temp elimination (preserving swap cycles and side-effect order)
// - Flow-sensitive local repeated immutable property-access CSE (refusing ->value
//   and property-writing blocks)
// - Non-callable ADT/scalar return propagation for closures and functions containing closures.
// Run after npm run build.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import { buildClosedAdtMap } from '../../../output/Phpurs.PhpPass.BranchClean.TcoTemps/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { empty as emptySet } from '../../../output/Data.Set/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const runPhp = (php, script) => {
  const code = `${withRuntime(php)}\nnamespace {\n$GLOBALS['Data_Unit_unit'] = null;\n${script}\n}\n`;
  const res = spawnSync('php', ['-d', 'xdebug.mode=off'], {
    input: code,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

const mkVar = (v) => new Ast.PhpVar(v);

test('BranchClean: tail-branch direct return, fallthrough refusal, simple ternary, unused labels', () => {
  const tailFn = new Ast.PhpPrivateFunction('tail_branch', [{ name: 'x', type_: 'int' }], 'int', [
    new Ast.PhpLabel('tco_loop_unused'),
    new Ast.PhpAssign('__t0', Ast.PhpNull.value),
    new Ast.PhpIf(
      new Ast.PhpBinOp('>', mkVar('x'), new Ast.PhpInt(0)),
      [
        new Ast.PhpAssign('__t1', Ast.PhpNull.value),
        new Ast.PhpIf(
          new Ast.PhpBinOp('>', mkVar('x'), new Ast.PhpInt(10)),
          [new Ast.PhpAssign('__t1', new Ast.PhpInt(2)), new Ast.PhpGoto('end_branch_1')],
          [],
        ),
        new Ast.PhpAssign('__t1', new Ast.PhpInt(1)),
        new Ast.PhpLabel('end_branch_1'),
        new Ast.PhpAssign('__t0', mkVar('__t1')),
        new Ast.PhpGoto('end_branch_0'),
      ],
      [],
    ),
    new Ast.PhpAssign('__t0', new Ast.PhpInt(0)),
    new Ast.PhpLabel('end_branch_0'),
    new Ast.PhpReturn(mkVar('__t0')),
  ]);

  // Non-tail fallthrough assignment inside if without goto MUST NOT turn into early return.
  const fallthroughFn = new Ast.PhpPrivateFunction(
    'fallthrough_refusal',
    [{ name: 'c', type_: 'bool' }],
    'int',
    [
      new Ast.PhpAssign('__t0', Ast.PhpNull.value),
      new Ast.PhpIf(mkVar('c'), [new Ast.PhpAssign('__t0', new Ast.PhpInt(1))], []),
      new Ast.PhpAssign('__t0', new Ast.PhpInt(2)),
      new Ast.PhpLabel('end_branch_0'),
      new Ast.PhpReturn(mkVar('__t0')),
    ],
  );

  // Non-tail simple branch folds into ternary.
  const ternaryFn = new Ast.PhpPrivateFunction(
    'simple_ternary',
    [{ name: 'x', type_: 'int' }],
    'int',
    [
      new Ast.PhpAssign('__t5', Ast.PhpNull.value),
      new Ast.PhpIf(
        new Ast.PhpBinOp('>', mkVar('x'), new Ast.PhpInt(0)),
        [new Ast.PhpAssign('__t5', new Ast.PhpInt(10)), new Ast.PhpGoto('end_branch_5')],
        [],
      ),
      new Ast.PhpAssign('__t5', new Ast.PhpInt(20)),
      new Ast.PhpLabel('end_branch_5'),
      new Ast.PhpReturn(new Ast.PhpBinOp('+', mkVar('__t5'), new Ast.PhpInt(1))),
    ],
  );

  const closedAdts = buildClosedAdtMap('CleanAst')('CleanAst_')([]);
  const file = BranchClean.optimize(closedAdts)({
    namespace: ['CleanAst'],
    rawDecls: [],
    decls: [
      { identifier: 'tail_branch', expression: tailFn },
      { identifier: 'fallthrough_refusal', expression: fallthroughFn },
      { identifier: 'simple_ternary', expression: ternaryFn },
    ],
    imports: [],
    arities: emptyMap,
  });

  const php = printPhpFile(false)('')(file.arities)(file);
  assert.doesNotMatch(php, /tco_loop_unused/);
  assert.doesNotMatch(php, /tail_branch[\s\S]*?end_branch_/);
  assert.match(php, /simple_ternary[\s\S]*?\? 10 : 20/);

  const out = runPhp(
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

  // List fold with Nil first, Cons second, $__tco temps, and repeated ($l)->{'value0'}
  const sumFn = new Ast.PhpPrivateFunction(
    'sum_pos',
    [
      { name: 'l', type_: '' },
      { name: 'acc', type_: 'int' },
    ],
    'int',
    [
      new Ast.PhpLabel('tco_loop_sum'),
      new Ast.PhpIf(
        new Ast.PhpInstanceOf(mkVar('l'), '\\LoopAst\\LoopAst_Nil'),
        [new Ast.PhpReturn(mkVar('acc'))],
        [],
      ),
      new Ast.PhpIf(
        new Ast.PhpInstanceOf(mkVar('l'), '\\LoopAst\\LoopAst_Cons'),
        [
          new Ast.PhpIf(
            new Ast.PhpBinOp(
              '>',
              new Ast.PhpPropertyAccess(mkVar('l'), 'value0'),
              new Ast.PhpInt(0),
            ),
            [
              new Ast.PhpAssign('__tco_0', new Ast.PhpPropertyAccess(mkVar('l'), 'value1')),
              new Ast.PhpAssign(
                '__tco_1',
                new Ast.PhpBinOp(
                  '+',
                  mkVar('acc'),
                  new Ast.PhpPropertyAccess(mkVar('l'), 'value0'),
                ),
              ),
              new Ast.PhpAssign('l', mkVar('__tco_0')),
              new Ast.PhpAssign('acc', mkVar('__tco_1')),
              new Ast.PhpGoto('tco_loop_sum'),
              new Ast.PhpAssign('__t9', Ast.PhpNull.value),
            ],
            [],
          ),
          new Ast.PhpAssign('__tco_2', new Ast.PhpPropertyAccess(mkVar('l'), 'value1')),
          new Ast.PhpAssign('l', mkVar('__tco_2')),
          new Ast.PhpGoto('tco_loop_sum'),
        ],
        [],
      ),
      new Ast.PhpThrow(new Ast.PhpRaw('"Failed pattern match at " . __FILE__ . ":" . __LINE__')),
    ],
  );

  // Swap cycle ($a, $b) = ($b, $a) MUST preserve staging temps.
  const swapCycleFn = new Ast.PhpPrivateFunction(
    'swap_cycle',
    [
      { name: 'n', type_: 'int' },
      { name: 'a', type_: 'int' },
      { name: 'b', type_: 'int' },
    ],
    'int',
    [
      new Ast.PhpLabel('tco_loop_swap'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<=', mkVar('n'), new Ast.PhpInt(0)),
        [
          new Ast.PhpReturn(
            new Ast.PhpBinOp(
              '+',
              new Ast.PhpBinOp('*', mkVar('a'), new Ast.PhpInt(10)),
              mkVar('b'),
            ),
          ),
        ],
        [],
      ),
      new Ast.PhpAssign('__tco_0', new Ast.PhpBinOp('-', mkVar('n'), new Ast.PhpInt(1))),
      new Ast.PhpAssign('__tco_1', mkVar('b')),
      new Ast.PhpAssign('__tco_2', mkVar('a')),
      new Ast.PhpAssign('n', mkVar('__tco_0')),
      new Ast.PhpAssign('a', mkVar('__tco_1')),
      new Ast.PhpAssign('b', mkVar('__tco_2')),
      new Ast.PhpGoto('tco_loop_swap'),
    ],
  );

  const file = BranchClean.optimize(closedAdts)({
    namespace: ['LoopAst'],
    rawDecls: [
      'final class LoopAst_Nil { public static $instance; public function __construct() {} } LoopAst_Nil::$instance = new LoopAst_Nil();',
      'final class LoopAst_Cons { public function __construct(public $value0, public $value1) {} }',
    ],
    decls: [
      { identifier: 'sum_pos', expression: sumFn },
      { identifier: 'swap_cycle', expression: swapCycleFn },
    ],
    imports: [],
    arities: emptyMap,
  });

  const php = printPhpFile(false)('')(file.arities)(file);
  const sumBody = php.slice(php.indexOf('function sum_pos'), php.indexOf('function swap_cycle'));
  assert.ok(
    sumBody.indexOf('LoopAst_Cons') < sumBody.indexOf('LoopAst_Nil'),
    'hot TCO back-edge Cons arm moves ahead of exit Nil arm',
  );
  assert.doesNotMatch(sumBody, /\$__tco_/, 'acyclic TCO temps eliminated');
  assert.match(sumBody, /\$__cse_0 = \(\$l\)->\{'value0'\}/, 'repeated value0 hoisted via CSE');
  assert.doesNotMatch(sumBody, /\$__t9/, 'dead code after goto stripped');

  const out = runPhp(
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

  const file = translate([])({
    name: 'NonCallDemo',
    bindings: [{ recursive: false, bindings: [mkBox] }],
    dataDecls: [{ name: 'Box', vars: [], constructors: [{ name: 'Box', fields: [T.Any.value] }] }],
    foreign: emptyMap,
    exports: emptySet,
    imports: emptySet,
    dataTypes: emptyMap,
    comments: [],
    reExports: emptySet,
    classDecls: [],
    implementations: emptyMap,
    directives: emptyMap,
  });

  const php = printPhpFile(false)('')(file.arities)(file);
  assert.doesNotMatch(
    php,
    /array_slice/,
    'both ADT-returning outer fn and Int-returning inner closure omit over-application check',
  );
  const out = runPhp(
    php,
    `
$b = \\NonCallDemo\\majNonmajCallmajDemo_mkmajBox(10);
echo ($b->value0)(5);
`,
  );
  assert.equal(out, '15');
});
