// Generalized regression tests for Wave 16:
// - Typed non-null Maybe deforestation (`??` coalesce) for STArray.peek and Array.index,
//   preserving FlaggedMaybe null-safety for Unit/Any/TypeVar elements.
// - Two-round bottom-up EffectDirect leaf inlining (e.g. swapAt calling peekOr).
// - Loop-invariant STArray reference hoisting (&$arr->value), constant-length \count
//   hoisting, 0-trip exit peeling, aliasing ($cur === $nxt), unset refcount cleanup,
//   back-edge CFG soundness, and unguarded-write refusal.
// Run after npm run build.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as StArrayHoist from '../../../output/Phpurs.PhpPass.StArrayHoist/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { empty as emptySet } from '../../../output/Data.Set/index.js';
import { Just, Nothing } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const intTy = T.Int.value;
const unitTy = T.Unit.value;
const anyTy = T.Any.value;
const arrIntTy = new T.Array(intTy);
const arrUnitTy = new T.Array(unitTy);
const stArrTy = (elemTy) => new T.ADT('Data.Array.ST.STArray', [], [anyTy, elemTy]);
const maybeTy = (elemTy) => new T.ADT('Data.Maybe.Maybe', [], [elemTy]);
const stTy = (retTy) => new T.ADT('Control.Monad.ST.Internal.ST', [], [anyTy, retTy]);

const litI = (n) => new S.Lit(new T.LitInt(n));
const local = (name, lvl) => new S.Local(new Just(name), lvl);
const qvar = (mod, name) => new S.Var(new T.Qualified(new Just(mod), name));
const stCall = (op, args) => new S.UncurriedEffectApp(qvar('Data.Array.ST', op), args);
const justVar = qvar('Data.Maybe', 'Just');
const nothingVar = qvar('Data.Maybe', 'Nothing');
const isTag = (tag, e) =>
  new S.PrimOp(new S.Op1(new S.OpIsTag(new T.Qualified(new Just('Data.Maybe'), tag)), e));
const val0 = (e) =>
  new S.Accessor(
    e,
    new S.GetCtorField(
      new T.Qualified(new Just('Data.Maybe'), 'Just'),
      T.SumType.value,
      'Maybe',
      'Just',
      'value0',
      0,
    ),
  );
const ebind = (name, lvl, v, b) => new S.EffectBind(new Just(name), lvl, v, b);
const epure = (e) => new S.EffectPure(e);
const defer = (e) => new S.EffectDefer(e);
const typed = (ty, expr) => new S.Typed(ty, expr);
const branch = (pairs, def) => new S.Branch(pairs, def);
const pair = (a, b) => new S.Pair(a, b);
const addI = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpAdd.value), a, b));
const ltI = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpLt.value), a, b));
const gteI = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpGte.value), a, b));

const matchMaybe = (mv, onJust, onNothing) =>
  branch([pair(isTag('Nothing', mv), onNothing)], onJust(val0(mv)));

const makeMod = (bindingGroups) => ({
  name: 'HoistDemo',
  bindings: bindingGroups,
  dataDecls: [],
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

const runPhp = (php, script) => {
  const code = `${withRuntime(php)}\nnamespace {\n$GLOBALS['Data_Unit_unit'] = null;\n${script}\n}\n`;
  const res = spawnSync('php', ['-d', 'xdebug.mode=off'], {
    input: code,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

test('StArrayHoist: typed non-null peek/index use ?? coalesce while Unit keeps FlaggedMaybe', () => {
  const a0 = local('arr', 0);
  const a1 = local('idx', 1);
  const m = local('m', 10);

  const peekIntFn = new Tuple(
    'peekInt',
    typed(
      new T.Func([stArrTy(intTy), intTy], stTy(intTy)),
      new S.Abs(
        [new Tuple(new Just('arr'), 0), new Tuple(new Just('idx'), 1)],
        defer(
          ebind(
            'm',
            10,
            typed(
              stTy(maybeTy(intTy)),
              stCall('peekImpl', [justVar, nothingVar, a1, typed(stArrTy(intTy), a0)]),
            ),
            epure(matchMaybe(m, (v) => v, litI(-1))),
          ),
        ),
      ),
    ),
  );

  const peekUnitFn = new Tuple(
    'peekUnit',
    typed(
      new T.Func([stArrTy(unitTy), intTy], stTy(intTy)),
      new S.Abs(
        [new Tuple(new Just('arr'), 0), new Tuple(new Just('idx'), 1)],
        defer(
          ebind(
            'm',
            10,
            typed(
              stTy(maybeTy(unitTy)),
              stCall('peekImpl', [justVar, nothingVar, a1, typed(stArrTy(unitTy), a0)]),
            ),
            epure(matchMaybe(m, () => litI(1), litI(0))),
          ),
        ),
      ),
    ),
  );

  const indexIntFn = new Tuple(
    'indexInt',
    typed(
      new T.Func([arrIntTy, intTy], intTy),
      new S.Abs(
        [new Tuple(new Just('arr'), 0), new Tuple(new Just('idx'), 1)],
        new S.Let(
          new Just('m'),
          10,
          typed(
            maybeTy(intTy),
            new S.UncurriedApp(qvar('Data.Array', 'indexImpl'), [
              justVar,
              nothingVar,
              typed(arrIntTy, a0),
              a1,
            ]),
          ),
          matchMaybe(m, (v) => v, litI(-1)),
        ),
      ),
    ),
  );

  const indexUnitFn = new Tuple(
    'indexUnit',
    typed(
      new T.Func([arrUnitTy, intTy], intTy),
      new S.Abs(
        [new Tuple(new Just('arr'), 0), new Tuple(new Just('idx'), 1)],
        new S.Let(
          new Just('m'),
          10,
          typed(
            maybeTy(unitTy),
            new S.UncurriedApp(qvar('Data.Array', 'indexImpl'), [
              justVar,
              nothingVar,
              typed(arrUnitTy, a0),
              a1,
            ]),
          ),
          matchMaybe(m, () => litI(1), litI(0)),
        ),
      ),
    ),
  );

  const file1 = translate([])(
    makeMod([
      { recursive: false, bindings: [peekIntFn] },
      { recursive: false, bindings: [peekUnitFn] },
      { recursive: false, bindings: [indexIntFn] },
      { recursive: false, bindings: [indexUnitFn] },
    ]),
  );
  const php = printPhpFile(false)('')(file1.arities)(file1);

  assert.match(php, /peekmajInt__phpurs_exact[\s\S]*?\?\? -1/);
  assert.match(php, /indexmajInt__phpurs_exact[\s\S]*?\?\? -1/);
  assert.match(php, /peekmajUnit__phpurs_exact[\s\S]*?\\count/);
  assert.match(php, /indexmajUnit__phpurs_exact[\s\S]*?\\count/);

  const out = runPhp(
    php,
    `
$stInt = (object)["value" => [10, 0, 30]];
$stUnit = (object)["value" => [null, null]];
echo json_encode([
  phpurs_execute_effect(\\HoistDemo\\majHoistmajDemo_peekmajInt__phpurs_exact($stInt, 1)),
  phpurs_execute_effect(\\HoistDemo\\majHoistmajDemo_peekmajInt__phpurs_exact($stInt, 5)),
  phpurs_execute_effect(\\HoistDemo\\majHoistmajDemo_peekmajUnit__phpurs_exact($stUnit, 0)),
  phpurs_execute_effect(\\HoistDemo\\majHoistmajDemo_peekmajUnit__phpurs_exact($stUnit, 2)),
  \\HoistDemo\\majHoistmajDemo_indexmajInt__phpurs_exact([10, 0, 30], 1),
  \\HoistDemo\\majHoistmajDemo_indexmajInt__phpurs_exact([10, 0, 30], -1),
  \\HoistDemo\\majHoistmajDemo_indexmajUnit__phpurs_exact([null], 0),
  \\HoistDemo\\majHoistmajDemo_indexmajUnit__phpurs_exact([null], 1),
]);
`,
  );
  assert.equal(out, '[0,-1,1,0,0,-1,1,0]');
});

test('StArrayHoist: 2-round EffectDirect inlining + STArray ref/len hoisting + aliasing & unset safety', () => {
  const arr = local('arr', 0);
  const idx = local('idx', 1);
  const i = local('i', 0);
  const j = local('j', 1);
  const arr2 = local('arr', 2);
  const cur = local('cur', 0);
  const nxt = local('nxt', 1);
  const n = local('n', 2);
  const k = local('k', 3);

  const peekOr = new Tuple(
    'peekOr',
    typed(
      new T.Func([stArrTy(intTy), intTy], stTy(intTy)),
      new S.Abs(
        [new Tuple(new Just('arr'), 0), new Tuple(new Just('idx'), 1)],
        defer(
          ebind(
            'm',
            10,
            typed(
              stTy(maybeTy(intTy)),
              stCall('peekImpl', [justVar, nothingVar, idx, typed(stArrTy(intTy), arr)]),
            ),
            epure(matchMaybe(local('m', 10), (v) => v, litI(0))),
          ),
        ),
      ),
    ),
  );

  const swapAt = new Tuple(
    'swapAt',
    typed(
      new T.Func([intTy, intTy, stArrTy(intTy)], stTy(intTy)),
      new S.Abs(
        [new Tuple(new Just('i'), 0), new Tuple(new Just('j'), 1), new Tuple(new Just('arr'), 2)],
        defer(
          ebind(
            'vi',
            20,
            new S.App(qvar('HoistDemo', 'peekOr'), [arr2, i]),
            ebind(
              'vj',
              21,
              new S.App(qvar('HoistDemo', 'peekOr'), [arr2, j]),
              ebind(
                '_',
                22,
                stCall('pokeImpl', [i, local('vj', 21), typed(stArrTy(intTy), arr2)]),
                ebind(
                  '_',
                  23,
                  stCall('pokeImpl', [j, local('vi', 20), typed(stArrTy(intTy), arr2)]),
                  epure(litI(0)),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  // TCO loop calling swapAt (2-level leaf) and copying cur -> nxt (aliasing test)
  const loopSelf = qvar('HoistDemo', 'stepLoop');
  const stepLoop = new Tuple(
    'stepLoop',
    typed(
      new T.Func([stArrTy(intTy), stArrTy(intTy), intTy, intTy], stTy(intTy)),
      new S.Abs(
        [
          new Tuple(new Just('cur'), 0),
          new Tuple(new Just('nxt'), 1),
          new Tuple(new Just('n'), 2),
          new Tuple(new Just('k'), 3),
        ],
        defer(
          branch(
            [pair(gteI(k, n), epure(k))],
            ebind(
              'v',
              30,
              new S.App(qvar('HoistDemo', 'peekOr'), [cur, k]),
              ebind(
                '_',
                31,
                stCall('pokeImpl', [k, addI(local('v', 30), litI(1)), typed(stArrTy(intTy), nxt)]),
                ebind(
                  '_',
                  32,
                  new S.App(qvar('HoistDemo', 'swapAt'), [k, k, nxt]),
                  new S.App(loopSelf, [cur, nxt, n, addI(k, litI(1))]),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  const file2 = translate([])(
    makeMod([
      { recursive: false, bindings: [peekOr] },
      { recursive: false, bindings: [swapAt] },
      { recursive: true, bindings: [stepLoop] },
    ]),
  );
  const php = printPhpFile(false)('')(file2.arities)(file2);

  // swapAt should be inlined into stepLoop and both STArray refs + length hoisted.
  assert.match(php, /\$__st_r_cur_0 = &\(\$cur_0\)->\{'value'\}/);
  assert.match(php, /\$__st_r_nxt_1 = &\(\$nxt_1\)->\{'value'\}/);
  assert.match(php, /\$__st_l_nxt_1 = \\count\(\$__st_r_nxt_1\)/);
  assert.match(php, /unset\(\$__st_r_cur_0\)/);
  assert.match(php, /unset\(\$__st_r_nxt_1\)/);
  assert.doesNotMatch(php, /stepmajLoop__phpurs_eff[\s\S]*?swapmajAt__phpurs_eff/);

  const out = runPhp(
    php,
    `
// 1. Distinct buffers
$a = (object)["value" => [10, 20, 30]];
$b = (object)["value" => [0, 0, 0]];
$r1 = phpurs_execute_effect(\\HoistDemo\\majHoistmajDemo_stepmajLoop__phpurs_exact($a, $b, 3, 0));
// 2. Aliased buffers ($cur === $nxt): writes must be visible through cur ref
$c = (object)["value" => [1, 2, 3]];
$r2 = phpurs_execute_effect(\\HoistDemo\\majHoistmajDemo_stepmajLoop__phpurs_exact($c, $c, 3, 0));
// 3. 0-trip call: should not crash even on empty or non-object handle
$r3 = phpurs_execute_effect(\\HoistDemo\\majHoistmajDemo_stepmajLoop__phpurs_exact(null, null, 0, 0));
// 4. Copy-on-write after unset: $b->value must be refcount-1 non-reference
$snap = $b->value;
$b->value[0] = 999;
echo json_encode([$r1, $a->value, $snap, $b->value[0], $r2, $c->value, $r3]);
`,
  );
  assert.equal(out, '[3,[10,20,30],[11,21,31],999,3,[2,3,4],0]');
});

test('StArrayHoist: CFG back-edge safety, unguarded-write count refusal, and plain array length hoist', () => {
  const mkVar = (v) => new Ast.PhpVar(v);
  const mkProp = (v) => new Ast.PhpPropertyAccess(mkVar(v), 'value');
  const mkCount = (e) => new Ast.PhpNamedCall('\\count', [e]);

  // 1. Branch ending in dead `goto end_branch` after `goto tco_loop_x` must NOT unset before back-edge.
  const cfgFunc = new Ast.PhpPrivateFunction(
    'cfg_loop',
    [
      { name: 'arr', type_: '' },
      { name: 'i', type_: '' },
      { name: 'n', type_: '' },
      { name: 'acc', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_cfg'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('>=', mkVar('i'), mkVar('n')),
        [new Ast.PhpReturn(mkVar('acc'))],
        [],
      ),
      new Ast.PhpAssign(
        'v',
        new Ast.PhpBinOp('??', new Ast.PhpArrayIndex(mkProp('arr'), mkVar('i')), new Ast.PhpInt(0)),
      ),
      new Ast.PhpIf(
        new Ast.PhpBinOp('>', mkVar('v'), new Ast.PhpInt(0)),
        [
          new Ast.PhpAssign('acc', new Ast.PhpBinOp('+', mkVar('acc'), mkVar('v'))),
          new Ast.PhpAssign('i', new Ast.PhpBinOp('+', mkVar('i'), new Ast.PhpInt(1))),
          new Ast.PhpGoto('tco_loop_cfg'),
          new Ast.PhpGoto('end_branch_dead'),
        ],
        [],
      ),
      new Ast.PhpAssign('i', new Ast.PhpBinOp('+', mkVar('i'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_cfg'),
      new Ast.PhpLabel('end_branch_dead'),
      new Ast.PhpReturn(mkVar('acc')),
    ],
  );

  // 2. Unguarded write (no 0 <= i < count check) must hoist ref but MUST NOT hoist \count.
  const unguardedFunc = new Ast.PhpPrivateFunction(
    'unguarded_loop',
    [
      { name: 'arr', type_: '' },
      { name: 'i', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_unguarded'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('>=', mkVar('i'), new Ast.PhpInt(3)),
        [new Ast.PhpReturn(mkCount(mkProp('arr')))],
        [],
      ),
      new Ast.PhpAssign('c', mkCount(mkProp('arr'))),
      new Ast.PhpAssignExpr(new Ast.PhpArrayIndex(mkProp('arr'), mkVar('c')), mkVar('i')),
      new Ast.PhpAssign('i', new Ast.PhpBinOp('+', mkVar('i'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_unguarded'),
    ],
  );

  // 3. Read-only plain array \count inside while loop gets hoisted to $__arr_l_xs.
  const plainLenFunc = new Ast.PhpPrivateFunction(
    'plain_len_loop',
    [{ name: 'xs', type_: '' }],
    '',
    [
      new Ast.PhpAssign('i', new Ast.PhpInt(0)),
      new Ast.PhpAssign('acc', new Ast.PhpInt(0)),
      new Ast.PhpWhile(new Ast.PhpBinOp('<', mkVar('i'), mkCount(mkVar('xs'))), [
        new Ast.PhpAssign(
          'acc',
          new Ast.PhpBinOp('+', mkVar('acc'), new Ast.PhpArrayIndex(mkVar('xs'), mkVar('i'))),
        ),
        new Ast.PhpAssign('i', new Ast.PhpBinOp('+', mkVar('i'), new Ast.PhpInt(1))),
      ]),
      new Ast.PhpReturn(mkVar('acc')),
    ],
  );

  const file = StArrayHoist.optimize({
    namespace: ['HoistAst'],
    rawDecls: [],
    decls: [
      { identifier: 'cfg_loop', expression: cfgFunc },
      { identifier: 'unguarded_loop', expression: unguardedFunc },
      { identifier: 'plain_len_loop', expression: plainLenFunc },
    ],
    imports: [],
    arities: emptyMap,
  });

  const php = printPhpFile(false)('')(file.arities)(file);
  assert.doesNotMatch(php, /unguarded_loop[\s\S]*?\$__st_l_arr/);
  assert.match(php, /plain_len_loop[\s\S]*?\$__arr_l_xs = \\count\(\$xs\)/);

  const out = runPhp(
    php,
    `
$a = (object)["value" => [3, 0, 5, 2]];
$b = (object)["value" => []];
echo json_encode([
  \\HoistAst\\cfg_loop($a, 0, 4, 0),
  \\HoistAst\\unguarded_loop($b, 0),
  $b->value,
  \\HoistAst\\plain_len_loop([4, 5, 6]),
]);
`,
  );
  assert.equal(out, '[10,3,[0,1,2],15]');
});
