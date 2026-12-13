// Multi-type regression tests for RecordBuilder folding, CodeUnits.length
// constant folding (ASCII / UTF-8 / UTF-16 surrogate pairs), Int32 wrapping,
// StaticSpec, ChurchBranch multi-consumer fusion, ParametricCurry, and
// CaseOfCase / DataElim dead-arm elimination.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  T,
  Just,
  Nothing,
  Tuple,
  v,
  loc,
  typed,
  lit,
  litStr,
  litNum,
  litBool,
  app,
  uapp,
  abs,
  let_,
  branch,
  fail,
  nonRec,
  recGroup,
  rec,
  prop,
  justCtor,
  nothingCtor,
  leftCtor,
  rightCtor,
  tupleCtor,
  tupleField,
  sumField,
  add,
  mulInt,
  subInt,
  eqInt,
  gte,
  isTag,
  int,
  str,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('RecordBuilder + CodeUnits.length + Int32 fold across Int/Number/String/Bool/Record/ADT/newtype', () => {
  const rbCopy = (r) => uapp(v('copyRecord', 'Record.Builder'), [r]);
  const rbInsert = (k, val, r) => uapp(v('unsafeInsert', 'Record.Builder'), [litStr(k), val, r]);
  const rbModify = (k, fn, r) => uapp(v('unsafeModify', 'Record.Builder'), [litStr(k), fn, r]);
  const rbRename = (k1, k2, r) =>
    uapp(v('unsafeRename', 'Record.Builder'), [litStr(k1), litStr(k2), r]);
  const rbDelete = (k, r) => uapp(v('unsafeDelete', 'Record.Builder'), [litStr(k), r]);

  const lenOf = (s) => app(v('length', 'Data.String.CodeUnits'), [litStr(s)]);
  const coerced = (e) => app(v('coerce', 'Safe.Coerce'), [rec([]), e]);

  const built = abs(
    [0, 1],
    let_(
      2,
      rbInsert('n', lit(41), rbCopy(rec([['extra', loc(0)]]))),
      rbDelete(
        'dropMe',
        rbRename(
          'old',
          'renamed',
          rbModify(
            'n',
            abs([10], add(loc(10), lit(1))),
            rbInsert(
              'dropMe',
              lit(99),
              rbInsert(
                'old',
                coerced(litStr('😀')),
                rbInsert(
                  'lens',
                  tupleCtor(lenOf(''), tupleCtor(lenOf('café'), lenOf('😀'))),
                  rbInsert(
                    'flt',
                    loc(1),
                    rbInsert(
                      'ok',
                      litBool(true),
                      rbInsert(
                        'nested',
                        rec([
                          ['wrap', add(lit(2147483647), lit(1))],
                          ['mul', mulInt(lit(65536), lit(65536))],
                        ]),
                        loc(2),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  const php = render([nonRec('built', built)]);

  assert.doesNotMatch(php, /Record_Builder/, 'Record.Builder folded completely at compile time');
  assert.doesNotMatch(php, /phpurs_cu_length/, 'literal CodeUnits.length folded at compile time');
  assert.doesNotMatch(php, /Safe_Coerce/, 'Safe.Coerce lowered to identity');

  runPhpWithStubs(
    php,
    `
$r = \\Demo\\majDemo_built__phpurs_exact(7, -0.0);
if ($r->n !== 42) throw new \\Exception('n: ' . $r->n);
if ($r->extra !== 7) throw new \\Exception('extra');
if ($r->renamed !== '😀') throw new \\Exception('renamed');
if (property_exists($r, 'dropMe') || property_exists($r, 'old')) throw new \\Exception('delete/rename leaked');
if ($r->ok !== true) throw new \\Exception('bool');
if (fdiv(1.0, $r->flt) !== -INF) throw new \\Exception('-0.0 lost');
if ($r->nested->wrap !== -2147483648 || $r->nested->mul !== 0) throw new \\Exception('int32 overflow');
if ($r->lens->value0 !== 0 || $r->lens->value1->value0 !== 4 || $r->lens->value1->value1 !== 2) {
  throw new \\Exception('utf16 len mismatch');
}
`,
  );
});

test('StaticSpec + CaseOfCase + DataElim dead-arm elimination across mixed types', () => {
  // Static dictionary with mixed Int/String/Number operations passed into a recursive loop
  const dict = nonRec(
    'opsDict',
    rec([
      ['step', abs([10, 11], add(loc(10), loc(11)))],
      ['tag', litStr('ok')],
      ['scale', litNum(0.5)],
    ]),
  );

  // Uses App(Var Data.Either.Right) and identity Left re-wrap to test dead-arm elimination
  const loopFn = recGroup(
    'specLoop',
    abs(
      [1, 2, 3],
      branch(
        [[gte(loc(2), lit(0)), loc(3)]],
        let_(
          4,
          branch(
            [[eqInt(loc(2), lit(-2)), app(v('Left', 'Data.Either'), [loc(3)])]],
            app(v('Right', 'Data.Either'), [app(prop(loc(1), 'step'), [loc(3), lit(10)])]),
          ),
          branch(
            [
              [
                isTag('Left', 'Data.Either', loc(4)),
                app(v('Left', 'Data.Either'), [
                  sumField(loc(4), 'Left', 'Either', 0, 'Data.Either'),
                ]),
              ],
              [
                isTag('Right', 'Data.Either', loc(4)),
                app(v('specLoop'), [
                  loc(1),
                  add(loc(2), lit(1)),
                  sumField(loc(4), 'Right', 'Either', 0, 'Data.Either'),
                ]),
              ],
            ],
            fail('either'),
          ),
        ),
      ),
    ),
  );

  const entry = nonRec('runSpec', abs([0], app(v('specLoop'), [v('opsDict'), lit(-4), loc(0)])));
  const php = render([dict, loopFn, entry]);

  assert.match(php, /__phpurs_spec_0_spec/, 'StaticSpec generated specialized recursive worker');

  runPhpWithStubs(
    php,
    `
$res = \\Demo\\majDemo_runmajSpec__phpurs_exact(5);
// i=-4 -> Right(15), i=-3 -> Right(25), i=-2 -> Left(25)
if (!($res instanceof \\Data\\Either\\Data_Either_Left) || $res->value0 !== 25) {
  throw new \\Exception('unexpected result: ' . var_export($res, true));
}
`,
  );
});

test('ChurchBranch multi-consumer fusion + escaping fallback + ParametricCurry positive/negative', () => {
  // 1. ChurchBranch producer (mkEv) + 2 consumers (useA, useB) fused with zero closures
  const mkEv = nonRec(
    'mkEv',
    abs(
      [10, 11],
      branch(
        [[eqInt(loc(10), lit(0)), abs([12], app(prop(loc(12), 'num'), [loc(11)]))]],
        abs([13], app(prop(loc(13), 'str'), [litStr('hi')])),
      ),
    ),
  );

  const useA = nonRec(
    'useA',
    abs(
      [20, 21],
      app(loc(21), [
        rec([
          ['num', abs([22], add(loc(20), loc(22)))],
          ['str', abs([23], add(loc(20), lit(2)))],
        ]),
      ]),
    ),
  );

  const useB = nonRec(
    'useB',
    abs(
      [30],
      app(loc(30), [
        rec([
          ['num', abs([31], mulInt(loc(31), lit(3)))],
          ['str', abs([32], lit(7))],
        ]),
      ]),
    ),
  );

  const fusedCaller = nonRec(
    'fusedCaller',
    abs(
      [40, 41],
      let_(
        42,
        app(v('mkEv'), [loc(40), loc(41)]),
        add(app(v('useA'), [lit(100), loc(42)]), app(v('useB'), [loc(42)])),
      ),
    ),
  );

  // Escaping consumer: `ev` returned inside a closure must NOT be mis-fused
  const escapingCaller = nonRec(
    'escapingCaller',
    abs(
      [50, 51],
      let_(
        52,
        app(v('mkEv'), [loc(50), loc(51)]),
        abs([53], add(app(v('useA'), [loc(53), loc(52)]), app(v('useB'), [loc(52)]))),
      ),
    ),
  );

  // 2. ParametricCurry POSITIVE: forall r. { a :: Int -> r, b :: String -> r } -> r
  const rVar = new T.TypeVar('r');
  const handlerRow = new T.Row(
    [new Tuple('a', new T.Func([int], rVar)), new Tuple('b', new T.Func([str], rVar))],
    Nothing.value,
  );
  const rank2Ty = new T.ForAll(['r'], new T.Func([new T.Record(handlerRow)], rVar));
  const paramApply = nonRec(
    'paramApply',
    typed(
      new T.Func([int, rank2Ty], int),
      abs(
        [60, 61],
        app(typed(rank2Ty, loc(61)), [
          rec([
            ['a', abs([62], add(loc(60), loc(62)))],
            ['b', abs([63], add(loc(60), lit(99)))],
          ]),
        ]),
      ),
    ),
  );

  // 3. ParametricCurry NEGATIVE: non-parametric ({ a :: Int -> Int, b :: String -> Int } -> Int)
  //    Calling `run h` may do `+ 1` on the Int result, so currying `r := Int -> Int` is UNSOUND
  //    and MUST NOT trigger.
  const monoRow = new T.Row(
    [new Tuple('a', new T.Func([int], int)), new Tuple('b', new T.Func([str], int))],
    Nothing.value,
  );
  const monoTy = new T.Func([new T.Record(monoRow)], int);
  const monoApply = nonRec(
    'monoApply',
    typed(
      new T.Func([int, monoTy], int),
      abs(
        [70, 71],
        app(typed(monoTy, loc(71)), [
          rec([
            ['a', abs([72], add(loc(70), loc(72)))],
            ['b', abs([73], add(loc(70), lit(99)))],
          ]),
        ]),
      ),
    ),
  );

  const php = render([mkEv, useA, useB, fusedCaller, escapingCaller, paramApply, monoApply]);

  const fusedSec = php.slice(
    php.indexOf('// Demo_fusedCaller'),
    php.indexOf('function majDemo_fusedmajCaller('),
  );
  assert.doesNotMatch(
    fusedSec,
    /mkmajEv|usemajA|usemajB/,
    'fusedCaller eliminated producer & consumers',
  );
  assert.doesNotMatch(fusedSec, /use \(/, 'fusedCaller has zero closure captures');

  const paramSec = php.slice(php.indexOf('// Demo_paramApply'), php.indexOf('// Demo_monoApply'));
  assert.match(
    paramSec,
    /static \$__phpurs_caf_/,
    'ParametricCurry enabled CAF hoisting on rank-2 handler record',
  );

  const monoSec = php.slice(php.indexOf('// Demo_monoApply'));
  assert.doesNotMatch(
    monoSec,
    /static \$__phpurs_caf_/,
    'ParametricCurry refused non-parametric monomorphic callback',
  );

  runPhpWithStubs(
    php,
    `
// fusedCaller(0, 5): (100 + 5) + (5 * 3) = 120; fusedCaller(1, 5): (100 + 2) + 7 = 109
if (\\Demo\\majDemo_fusedmajCaller__phpurs_exact(0, 5) !== 120) throw new \\Exception('fused 0');
if (\\Demo\\majDemo_fusedmajCaller__phpurs_exact(1, 5) !== 109) throw new \\Exception('fused 1');

// escapingCaller preserves semantics when ev escapes into closure
$esc0 = \\Demo\\majDemo_escapingmajCaller__phpurs_exact(0, 5);
$esc1 = \\Demo\\majDemo_escapingmajCaller__phpurs_exact(1, 5);
if ($esc0(100) !== 120 || $esc1(100) !== 109) throw new \\Exception('escaping mismatch');

// paramApply with rank-2 dispatcher
$evA = function($h) { $__n = \\func_num_args(); $__r = ($h->a)(7); return $__n > 1 ? $__r(...\\array_slice(\\func_get_args(), 1)) : $__r; };
$evB = function($h) { $__n = \\func_num_args(); $__r = ($h->b)('x'); return $__n > 1 ? $__r(...\\array_slice(\\func_get_args(), 1)) : $__r; };
if (\\Demo\\majDemo_parammajApply__phpurs_exact(10, $evA) !== 17) throw new \\Exception('paramApply a');
if (\\Demo\\majDemo_parammajApply__phpurs_exact(10, $evB) !== 109) throw new \\Exception('paramApply b');

// monoApply with non-parametric inspector that adds 1 to the Int result (would crash if curried!)
$inspector = function($h) { return ($h->a)(7) + 1; };
if (\\Demo\\majDemo_monomajApply__phpurs_exact(10, $inspector) !== 18) throw new \\Exception('monoApply');
`,
  );
});

test('StaticSpec & Simplify preserve distinct (Maybe Ident, Level) binders and avoid beta-capture', () => {
  // Two distinct binders sharing the same numeric Level (Nothing, 9) vs (Just "named", 9)
  // inside a dictionary method specialized by StaticSpec, plus an over-applied lambda whose
  // second argument references a Level colliding with the first parameter's Level.
  const anonLoc = (lvl) => new S.Local(Nothing.value, lvl);
  const namedLoc = (name, lvl) => new S.Local(new Just(name), lvl);
  const namedLet = (name, lvl, val, body) => new S.Let(new Just(name), lvl, val, body);
  const anonAbs = (lvls, body) =>
    new S.Abs(
      lvls.map((n) => new Tuple(Nothing.value, n)),
      body,
    );

  const cmpDict = nonRec(
    'cmpDict',
    rec([
      [
        'combine',
        anonAbs(
          [9, 10],
          namedLet('tmp', 9, add(anonLoc(9), lit(100)), add(namedLoc('tmp', 9), anonLoc(10))),
        ),
      ],
    ]),
  );

  // Over-applied lambda (BetaOver): ((\a -> \b -> a + b) argA) argB where argB references Level 1
  const betaCapture = nonRec(
    'betaCapture',
    abs(
      [1, 2],
      app(abs([1], abs([3], add(loc(1), loc(3)))), [add(loc(2), lit(10)), add(loc(1), lit(1))]),
    ),
  );

  const loop = recGroup(
    'loopCmp',
    abs(
      [1, 2, 3],
      branch(
        [[gte(loc(2), lit(0)), loc(3)]],
        app(v('loopCmp'), [
          loc(1),
          add(loc(2), lit(1)),
          app(prop(loc(1), 'combine'), [loc(3), loc(2)]),
        ]),
      ),
    ),
  );

  const entry = nonRec('runBinder', abs([0], app(v('loopCmp'), [v('cmpDict'), lit(-3), loc(0)])));
  const php = render([cmpDict, loop, entry, betaCapture]);

  const specSec = php.slice(php.indexOf('// Demo___phpurs_spec_0_loopCmp_0'));
  assert.doesNotMatch(
    specSec,
    /\$__local_var_9\b/,
    'no leaked unbound anonymous local var in spec worker',
  );

  runPhpWithStubs(
    php,
    `
// loopCmp(-3, 5): (5+100-3)=102 -> (102+100-2)=200 -> (200+100-1)=299
if (\\Demo\\majDemo_runmajBinder__phpurs_exact(5) !== 299) {
  throw new \\Exception('binder collision: ' . \\Demo\\majDemo_runmajBinder__phpurs_exact(5));
}
// betaCapture(100, 7): (7 + 10) + (100 + 1) = 118 (capture bug would compute (7+10) + ((7+10)+1) = 35!)
if (\\Demo\\majDemo_betamajCapture__phpurs_exact(100, 7) !== 118) {
  throw new \\Exception('betaCapture: ' . \\Demo\\majDemo_betamajCapture__phpurs_exact(100, 7));
}
`,
  );
});
