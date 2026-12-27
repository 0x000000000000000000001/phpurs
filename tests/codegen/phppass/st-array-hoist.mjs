// Regression tests for Phpurs.PhpPass.StArrayHoist and multi-round EffectDirect inlining:
// - Two-round bottom-up EffectDirect leaf inlining (swapAt calling peekOr)
// - Loop-invariant STArray reference hoisting (&$arr->value), constant-length \count
//   hoisting, 0-trip exit peeling, aliasing ($cur === $nxt), unset refcount cleanup
// - CFG back-edge soundness, unguarded-write count refusal, and plain array length hoist.
// (Typed non-null Maybe deforestation tests live in codegen/st-array-intrinsics.mjs.)
import assert from 'node:assert/strict';
import test from 'node:test';
import * as StArrayHoist from '../../../output/Phpurs.PhpPass.StArrayHoist/index.js';
import { execPhpWithRuntime } from '../fixtures/runtime.mjs';
import {
  S,
  T,
  Just,
  Tuple,
  int as intTy,
  any as anyTy,
  typed,
  v,
  loc,
  lit,
  app,
  branch,
  ebind,
  epure,
  defer,
  add,
  gte,
  isTag,
  justVal0,
  makeModule,
  renderModule,
} from '../fixtures/tast-builders.mjs';
import {
  v as pVar,
  int as pInt,
  bin,
  assign,
  assignExpr,
  ret,
  prop as pProp,
  idx,
  if_,
  while_,
  label,
  goto_,
  raw,
  namedCall,
  privFn,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

const stArrTy = (elemTy) => new T.ADT('Data.Array.ST.STArray', [], [anyTy, elemTy]);
const maybeTy = (elemTy) => new T.ADT('Data.Maybe.Maybe', [], [elemTy]);
const stTy = (retTy) => new T.ADT('Control.Monad.ST.Internal.ST', [], [anyTy, retTy]);
const stCall = (op, args) => new S.UncurriedEffectApp(v(op, 'Data.Array.ST'), args);
const justVar = v('Just', 'Data.Maybe');
const nothingVar = v('Nothing', 'Data.Maybe');
const matchMaybe = (mv, onJust, onNothing) =>
  branch([[isTag('Nothing', 'Data.Maybe', mv), onNothing]], onJust(justVal0(mv)));

test('StArrayHoist: 2-round EffectDirect inlining, STArray ref/len hoisting, aliasing, and unset safety', () => {
  const arr = loc(0, 'arr');
  const idxVar = loc(1, 'idx');
  const i = loc(0, 'i');
  const j = loc(1, 'j');
  const arr2 = loc(2, 'arr');
  const cur = loc(0, 'cur');
  const nxt = loc(1, 'nxt');
  const n = loc(2, 'n');
  const k = loc(3, 'k');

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
              stCall('peekImpl', [justVar, nothingVar, idxVar, typed(stArrTy(intTy), arr)]),
            ),
            epure(matchMaybe(loc(10, 'm'), (x) => x, lit(0))),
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
            app(v('peekOr', 'HoistDemo'), [arr2, i]),
            ebind(
              'vj',
              21,
              app(v('peekOr', 'HoistDemo'), [arr2, j]),
              ebind(
                '_',
                22,
                stCall('pokeImpl', [i, loc(21, 'vj'), typed(stArrTy(intTy), arr2)]),
                ebind(
                  '_',
                  23,
                  stCall('pokeImpl', [j, loc(20, 'vi'), typed(stArrTy(intTy), arr2)]),
                  epure(lit(0)),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  const loopSelf = v('stepLoop', 'HoistDemo');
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
            [[gte(k, n), epure(k)]],
            ebind(
              'v',
              30,
              app(v('peekOr', 'HoistDemo'), [cur, k]),
              ebind(
                '_',
                31,
                stCall('pokeImpl', [k, add(loc(30, 'v'), lit(1)), typed(stArrTy(intTy), nxt)]),
                ebind(
                  '_',
                  32,
                  app(v('swapAt', 'HoistDemo'), [k, k, nxt]),
                  app(loopSelf, [cur, nxt, n, add(k, lit(1))]),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  const php = renderModule(
    makeModule(
      [
        { recursive: false, bindings: [peekOr] },
        { recursive: false, bindings: [swapAt] },
        { recursive: true, bindings: [stepLoop] },
      ],
      { name: 'HoistDemo' },
    ),
  );

  assert.match(php, /\$__st_r_cur_0 = &\(\$cur_0\)->\{'value'\}/);
  assert.match(php, /\$__st_r_nxt_1 = &\(\$nxt_1\)->\{'value'\}/);
  assert.match(php, /\$__st_l_nxt_1 = \\count\(\$__st_r_nxt_1\)/);
  assert.match(php, /unset\(\$__st_r_cur_0\)/);
  assert.match(php, /unset\(\$__st_r_nxt_1\)/);
  const stepEffStart = php.indexOf('function majHoistmajDemo_stepmajLoop__phpurs_eff(');
  const stepEffEnd = php.indexOf('\n}\n', stepEffStart);
  assert.ok(stepEffStart >= 0 && stepEffEnd > stepEffStart, 'stepLoop__phpurs_eff emitted');
  assert.doesNotMatch(php.slice(stepEffStart, stepEffEnd), /swapmajAt__phpurs_eff/);

  const out = execPhpWithRuntime(
    php,
    `
$GLOBALS['Data_Unit_unit'] = null;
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
  const mkProp = (name) => pProp(pVar(name), 'value');
  const mkCount = (e) => namedCall('\\count', [e]);

  const cfgFunc = privFn(
    'cfg_loop',
    ['arr', 'i', 'n', 'acc'],
    [
      label('tco_loop_cfg'),
      if_(bin('>=', pVar('i'), pVar('n')), [ret(pVar('acc'))]),
      assign('v', bin('??', idx(mkProp('arr'), pVar('i')), pInt(0))),
      if_(bin('>', pVar('v'), pInt(0)), [
        assign('acc', bin('+', pVar('acc'), pVar('v'))),
        assign('i', bin('+', pVar('i'), pInt(1))),
        goto_('tco_loop_cfg'),
        goto_('end_branch_dead'),
      ]),
      assign('i', bin('+', pVar('i'), pInt(1))),
      goto_('tco_loop_cfg'),
      label('end_branch_dead'),
      ret(pVar('acc')),
    ],
  );

  const unguardedFunc = privFn(
    'unguarded_loop',
    ['arr', 'i'],
    [
      label('tco_loop_unguarded'),
      if_(bin('>=', pVar('i'), pInt(3)), [ret(mkCount(mkProp('arr')))]),
      assign('c', mkCount(mkProp('arr'))),
      assignExpr(idx(mkProp('arr'), pVar('c')), pVar('i')),
      assign('i', bin('+', pVar('i'), pInt(1))),
      goto_('tco_loop_unguarded'),
    ],
  );

  const plainLenFunc = privFn(
    'plain_len_loop',
    ['xs'],
    [
      assign('i', pInt(0)),
      assign('acc', pInt(0)),
      while_(bin('<', pVar('i'), mkCount(pVar('xs'))), [
        assign('acc', bin('+', pVar('acc'), idx(pVar('xs'), pVar('i')))),
        assign('i', bin('+', pVar('i'), pInt(1))),
      ]),
      ret(pVar('acc')),
    ],
  );

  const file = StArrayHoist.optimize(
    makePhpFile('HoistAst', [cfgFunc, unguardedFunc, plainLenFunc]),
  );

  const php = printPhp(file);
  assert.doesNotMatch(php, /unguarded_loop[\s\S]*?\$__st_l_arr/);
  assert.match(php, /plain_len_loop[\s\S]*?\$__arr_l_xs = \\count\(\$xs\)/);

  const out = execPhpWithRuntime(
    php,
    `
$GLOBALS['Data_Unit_unit'] = null;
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

test('StArrayHoist: hoists boxed raw push ($v)->value[] while refusing length hoist on pushed handles', () => {
  const mkProp = (name) => pProp(pVar(name), 'value');
  const mkCount = (e) => namedCall('\\count', [e]);

  const pushOnly = privFn(
    'push_only',
    ['out', 'n'],
    [
      assign('i', pInt(0)),
      while_(bin('<', pVar('i'), pVar('n')), [
        assignExpr(raw("($out)->{'value'}[]"), pVar('i')),
        assign('i', bin('+', pVar('i'), pInt(1))),
      ]),
      ret(mkCount(mkProp('out'))),
    ],
  );

  const pushAndRead = privFn(
    'push_and_read',
    ['out', 'n'],
    [
      assign('i', pInt(0)),
      while_(bin('<', pVar('i'), pVar('n')), [
        assign('len', mkCount(mkProp('out'))),
        assignExpr(raw("($out)->{'value'}[]"), pVar('len')),
        assign('i', bin('+', pVar('i'), pInt(1))),
      ]),
      ret(mkProp('out')),
    ],
  );

  const file = StArrayHoist.optimize(makePhpFile('PushHoist', [pushOnly, pushAndRead]));
  const php = printPhp(file);

  assert.match(php, /push_only[\s\S]*?\$__st_r_out = &\(\$out\)->\{'value'\}/);
  assert.match(php, /push_only[\s\S]*?\$__st_r_out\[\] = \$i/);
  assert.match(php, /push_and_read[\s\S]*?\$__st_r_out = &\(\$out\)->\{'value'\}/);
  assert.doesNotMatch(
    php.slice(php.indexOf('function push_and_read(')),
    /\$__st_l_out/,
    'pushed STArray must not hoist its dynamic length',
  );

  const out = execPhpWithRuntime(
    php,
    `
$a = (object)['value' => []];
$b = (object)['value' => [10]];
echo json_encode([
  \\PushHoist\\push_only($a, 4),
  $a->value,
  \\PushHoist\\push_and_read($b, 3),
]);
`,
  );
  assert.equal(out, '[4,[0,1,2,3],[10,1,2,3]]');
});
