// Direct lowering of Data.Array.ST intrinsics, EffectBind Maybe deforestation
// (typed non-null ?? coalesce vs null/Unit FlaggedMaybe), and local non-escaping
// STArray unboxing with escape-analysis fallbacks.
import assert from 'node:assert/strict';
import test from 'node:test';
import { execPhpWithRuntime } from '../fixtures/runtime.mjs';
import {
  S,
  T,
  Just,
  Tuple,
  int as intTy,
  unit as unitTy,
  any as anyTy,
  typed,
  v,
  loc,
  lit,
  litArr,
  app,
  uapp,
  let_,
  branch,
  fail,
  ebind,
  epure,
  defer,
  nonRec,
  isTag,
  justVal0,
  render,
} from '../fixtures/tast-builders.mjs';

const arrIntTy = new T.Array(intTy);
const arrUnitTy = new T.Array(unitTy);
const arrAnyTy = new T.Array(anyTy);
const stArrTy = (elemTy) => new T.ADT('Data.Array.ST.STArray', [], [anyTy, elemTy]);
const maybeTy = (elemTy) => new T.ADT('Data.Maybe.Maybe', [], [elemTy]);
const stTy = (retTy) => new T.ADT('Control.Monad.ST.Internal.ST', [], [anyTy, retTy]);
const stCall = (op, args) => new S.UncurriedEffectApp(v(op, 'Data.Array.ST'), args);
const justVar = v('Just', 'Data.Maybe');
const nothingVar = v('Nothing', 'Data.Maybe');
const fn = (name, args, ret, body, argNames = null) =>
  nonRec(
    name,
    typed(
      new T.Func(args, ret),
      new S.Abs(
        args.map((_, n) => new Tuple(new Just(argNames ? argNames[n] : 'x' + n), n)),
        typed(ret, body),
      ),
    ),
  );
const stRun = (e) => app(v('run', 'Control.Monad.ST.Internal'), [defer(e)]);
const stFor = (lo, hi, pName, pLvl, body) =>
  app(v('for', 'Control.Monad.ST.Internal'), [
    lo,
    hi,
    new S.Abs([new Tuple(new Just(pName), pLvl)], defer(body)),
  ]);
const matchMaybe = (mv, onJust, onNothing) =>
  branch(
    [
      [isTag('Just', 'Data.Maybe', mv), onJust(justVal0(mv))],
      [isTag('Nothing', 'Data.Maybe', mv), onNothing],
    ],
    fail('match'),
  );
const matchMaybeDefault = (mv, onJust, onNothing) =>
  branch([[isTag('Nothing', 'Data.Maybe', mv), onNothing]], onJust(justVal0(mv)));

test('STArray intrinsics: unboxed local STArray, FlaggedMaybe null safety, COW thaw/freeze, and escape fallbacks', () => {
  const a0 = loc(0);
  const a1 = loc(1);
  const arr = loc(10, 'arr');
  const m = loc(11, 'm');
  const idx = loc(12, 'i');
  const cl = loc(13, 'cl');

  const unboxedLitPop = stRun(
    ebind(
      'arr',
      10,
      v('new', 'Data.Array.ST'),
      ebind(
        '_',
        15,
        stCall('pushAllImpl', [litArr([lit(1), lit(2), a0]), arr]),
        ebind(
          'm',
          11,
          stCall('popImpl', [justVar, nothingVar, arr]),
          epure(matchMaybe(m, (x) => x, lit(-1))),
        ),
      ),
    ),
  );

  const emptyPop = stRun(
    ebind(
      'arr',
      10,
      v('new', 'Data.Array.ST'),
      ebind(
        'm',
        11,
        stCall('popImpl', [justVar, nothingVar, arr]),
        epure(matchMaybe(m, (x) => x, lit(-99))),
      ),
    ),
  );

  const nullElemSound = stRun(
    ebind(
      'arr',
      10,
      v('new', 'Data.Array.ST'),
      ebind(
        '_',
        15,
        stCall('pushImpl', [a0, arr]),
        ebind(
          'm',
          11,
          stCall('peekImpl', [justVar, nothingVar, lit(0), arr]),
          epure(matchMaybe(m, () => lit(1), lit(0))),
        ),
      ),
    ),
  );

  const nullPopSound = stRun(
    ebind(
      'arr',
      10,
      v('new', 'Data.Array.ST'),
      ebind(
        '_',
        15,
        stCall('pushImpl', [a0, arr]),
        ebind(
          'm',
          11,
          stCall('popImpl', [justVar, nothingVar, arr]),
          epure(matchMaybe(m, () => lit(1), lit(0))),
        ),
      ),
    ),
  );

  const forAndOps = stRun(
    ebind(
      'arr',
      10,
      v('new', 'Data.Array.ST'),
      ebind(
        '_',
        15,
        stFor(lit(0), a0, 'i', 12, stCall('pushImpl', [idx, arr])),
        ebind(
          '_',
          16,
          stCall('pokeImpl', [lit(1), lit(99), arr]),
          ebind(
            '_',
            17,
            stCall('pushAllImpl', [a1, arr]),
            ebind(
              'm',
              11,
              stCall('shiftImpl', [justVar, nothingVar, arr]),
              ebind(
                '_',
                18,
                stCall('unshiftAllImpl', [litArr([lit(77)]), arr]),
                ebind(
                  '_',
                  19,
                  stCall('spliceImpl', [lit(2), lit(1), litArr([lit(88)]), arr]),
                  ebind(
                    'cl',
                    13,
                    stCall('cloneImpl', [arr]),
                    ebind('_', 20, stCall('pushImpl', [lit(555), cl]), stCall('freezeImpl', [arr])),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  const thawMutate = stRun(
    ebind(
      'arr',
      10,
      stCall('thawImpl', [a0]),
      ebind('_', 15, stCall('pokeImpl', [lit(0), lit(999), arr]), stCall('freezeImpl', [arr])),
    ),
  );

  const escapingClosure = stRun(
    ebind(
      'arr',
      10,
      v('new', 'Data.Array.ST'),
      ebind(
        '_',
        15,
        app(v('invoke', 'Demo'), [
          new S.Abs([new Tuple(new Just('k'), 14)], defer(stCall('pushImpl', [loc(14, 'k'), arr]))),
          a0,
        ]),
        stCall('unsafeFreezeImpl', [arr]),
      ),
    ),
  );

  const escapingReturn = stRun(
    ebind(
      'arr',
      10,
      v('new', 'Data.Array.ST'),
      ebind('_', 15, stCall('pushImpl', [a0, arr]), epure(arr)),
    ),
  );

  const closedPureThaw = stRun(
    ebind(
      'arr',
      10,
      stCall('thawImpl', [app(v('replicate', 'Data.Array'), [lit(3), lit(10)])]),
      ebind(
        '_',
        15,
        app(
          new S.Abs([new Tuple(new Just('k'), 14)], defer(stCall('pushImpl', [loc(14, 'k'), arr]))),
          [a0],
        ),
        stCall('unsafeFreezeImpl', [arr]),
      ),
    ),
  );

  const arrayIndexDeforest = let_(
    11,
    uapp(v('indexImpl', 'Data.Array'), [justVar, nothingVar, a0, a1]),
    matchMaybe(m, (x) => x, lit(-1)),
    'm',
  );
  const arrayIndexNullSound = let_(
    11,
    uapp(v('indexImpl', 'Data.Array'), [justVar, nothingVar, a0, a1]),
    matchMaybe(m, () => lit(1), lit(0)),
    'm',
  );

  const php = render([
    fn('unboxedLitPop', [intTy], intTy, unboxedLitPop),
    fn('emptyPop', [intTy], intTy, emptyPop),
    fn('nullElemSound', [anyTy], intTy, nullElemSound),
    fn('nullPopSound', [anyTy], intTy, nullPopSound),
    fn('forAndOps', [intTy, arrIntTy], arrIntTy, forAndOps),
    fn('thawMutate', [arrIntTy], arrIntTy, thawMutate),
    fn('escapingClosure', [intTy], arrIntTy, escapingClosure),
    fn('escapingReturn', [intTy], anyTy, escapingReturn),
    fn('closedPureThaw', [intTy], arrIntTy, closedPureThaw),
    fn('arrayIndexDeforest', [arrIntTy, intTy], intTy, arrayIndexDeforest),
    fn('arrayIndexNullSound', [arrIntTy, intTy], intTy, arrayIndexNullSound),
  ]);

  const unboxedFnMatch = php.match(
    /function majDemo_unboxedmajLitmajPop__phpurs_exact[\s\S]*?\n\}/,
  );
  assert.ok(unboxedFnMatch, 'unboxedLitPop generated');
  assert.match(unboxedFnMatch[0], /\$__st_u_/, 'unboxedLitPop unboxes STArray to local PHP array');
  assert.match(
    unboxedFnMatch[0],
    /\\array_push\(/,
    'unboxedLitPop uses array_push for literal pushAll',
  );
  assert.match(unboxedFnMatch[0], /\$__st_ok_/, 'unboxedLitPop deforests Maybe with boolean flag');
  assert.doesNotMatch(
    unboxedFnMatch[0],
    /Data_Maybe_Just/,
    'unboxedLitPop allocates no Maybe Just',
  );
  assert.doesNotMatch(
    unboxedFnMatch[0],
    /\(object\)\["value"/,
    'unboxedLitPop allocates no stdClass box',
  );

  const escRetMatch = php.match(/function majDemo_escapingmajReturn__phpurs_exact[\s\S]*?\n\}/);
  assert.ok(escRetMatch, 'escapingReturn generated');
  assert.match(
    escRetMatch[0],
    /\(object\)\["value" => \[\]\]/,
    'escapingReturn keeps boxed stdClass',
  );

  const escClMatch = php.match(/function majDemo_escapingmajClosure__phpurs_exact[\s\S]*?\n\}/);
  assert.ok(escClMatch, 'escapingClosure generated');
  assert.match(
    escClMatch[0],
    /\(object\)\["value" => \[\]\]/,
    'escapingClosure keeps boxed stdClass',
  );

  const arrIdxMatch = php.match(
    /function majDemo_arraymajIndexmajDeforest__phpurs_exact[\s\S]*?\n\}/,
  );
  assert.ok(arrIdxMatch, 'arrayIndexDeforest generated');
  assert.match(arrIdxMatch[0], /\$__ai_ok_/, 'Data.Array.indexImpl deforests to boolean flag');
  assert.doesNotMatch(
    arrIdxMatch[0],
    /Data_Maybe_Just/,
    'Data.Array.indexImpl allocates no Maybe Just',
  );

  const harness = `
  $GLOBALS['Data_Unit_unit'] = null;
  $GLOBALS['Demo_invoke'] = static function ($f, $x = null) {
    $run = static function ($x) use ($f) { return $f($x); };
    return \\func_num_args() < 2 ? $run : $run($x);
  };
  $GLOBALS['Data_Array_replicate'] = static function ($n, $v = null) {
    $run = static function ($v) use ($n) { return \\array_fill(0, $n, $v); };
    return \\func_num_args() < 2 ? $run : $run($v);
  };
  $orig = [1, 2, 3];
  $thawed = ($GLOBALS['Demo_thawMutate'])($orig);
  $escObj = ($GLOBALS['Demo_escapingReturn'])(42);
  $caf1 = ($GLOBALS['Demo_closedPureThaw'])(1);
  $caf2 = ($GLOBALS['Demo_closedPureThaw'])(2);
  $out = [
    'unboxedLitPop' => ($GLOBALS['Demo_unboxedLitPop'])(77),
    'emptyPop' => ($GLOBALS['Demo_emptyPop'])(0),
    'nullElemSound' => ($GLOBALS['Demo_nullElemSound'])(null),
    'nullPopSound' => ($GLOBALS['Demo_nullPopSound'])(null),
    'forAndOps' => ($GLOBALS['Demo_forAndOps'])(3)([10, 20]),
    'origAfterThaw' => $orig,
    'thawed' => $thawed,
    'escapingClosure' => ($GLOBALS['Demo_escapingClosure'])(123),
    'escObjIsObj' => \\is_object($escObj),
    'escObjVal' => $escObj->value,
    'caf1' => $caf1,
    'caf2' => $caf2,
    'arrIdxHit' => ($GLOBALS['Demo_arrayIndexDeforest'])([10, 20, 30])(1),
    'arrIdxNull' => ($GLOBALS['Demo_arrayIndexNullSound'])([null, 20])(0),
    'arrIdxOob' => ($GLOBALS['Demo_arrayIndexDeforest'])([10, 20])(5),
    'arrIdxNeg' => ($GLOBALS['Demo_arrayIndexDeforest'])([10, 20])(-1),
  ];
  echo \\json_encode($out);
`;

  const out = JSON.parse(execPhpWithRuntime(php, harness));
  assert.equal(out.unboxedLitPop, 77);
  assert.equal(out.emptyPop, -99);
  assert.equal(out.nullElemSound, 1, 'peek on null element MUST match Just');
  assert.equal(out.nullPopSound, 1, 'pop on null element MUST match Just');
  assert.deepEqual(out.forAndOps, [77, 99, 88, 10, 20]);
  assert.deepEqual(
    out.origAfterThaw,
    [1, 2, 3],
    'thaw + poke must not mutate original immutable array',
  );
  assert.deepEqual(out.thawed, [999, 2, 3]);
  assert.deepEqual(
    out.escapingClosure,
    [123],
    'mutation inside closure on escaped STArray must be visible',
  );
  assert.equal(out.escObjIsObj, true);
  assert.deepEqual(out.escObjVal, [42]);
  assert.deepEqual(out.caf1, [10, 10, 10, 1], 'first closedPureThaw call');
  assert.deepEqual(
    out.caf2,
    [10, 10, 10, 2],
    'second closedPureThaw call must not share mutable STArray CAF',
  );
  assert.equal(out.arrIdxHit, 20);
  assert.equal(out.arrIdxNull, 1, 'Data.Array.indexImpl on null element MUST match Just');
  assert.equal(out.arrIdxOob, -1);
  assert.equal(out.arrIdxNeg, -1);
});

test('STArray & Array.index Maybe deforestation: typed non-null uses ?? coalesce while Unit keeps FlaggedMaybe', () => {
  const a0 = loc(0, 'arr');
  const a1 = loc(1, 'idx');
  const m = loc(10, 'm');

  const php = render([
    fn(
      'peekInt',
      [stArrTy(intTy), intTy],
      stTy(intTy),
      defer(
        ebind(
          'm',
          10,
          typed(
            stTy(maybeTy(intTy)),
            stCall('peekImpl', [justVar, nothingVar, a1, typed(stArrTy(intTy), a0)]),
          ),
          epure(matchMaybeDefault(m, (x) => x, lit(-1))),
        ),
      ),
      ['arr', 'idx'],
    ),
    fn(
      'peekUnit',
      [stArrTy(unitTy), intTy],
      stTy(intTy),
      defer(
        ebind(
          'm',
          10,
          typed(
            stTy(maybeTy(unitTy)),
            stCall('peekImpl', [justVar, nothingVar, a1, typed(stArrTy(unitTy), a0)]),
          ),
          epure(matchMaybeDefault(m, () => lit(1), lit(0))),
        ),
      ),
      ['arr', 'idx'],
    ),
    fn(
      'indexInt',
      [arrIntTy, intTy],
      intTy,
      let_(
        10,
        typed(
          maybeTy(intTy),
          uapp(v('indexImpl', 'Data.Array'), [justVar, nothingVar, typed(arrIntTy, a0), a1]),
        ),
        matchMaybeDefault(m, (x) => x, lit(-1)),
        'm',
      ),
      ['arr', 'idx'],
    ),
    fn(
      'indexUnit',
      [arrUnitTy, intTy],
      intTy,
      let_(
        10,
        typed(
          maybeTy(unitTy),
          uapp(v('indexImpl', 'Data.Array'), [justVar, nothingVar, typed(arrUnitTy, a0), a1]),
        ),
        matchMaybeDefault(m, () => lit(1), lit(0)),
        'm',
      ),
      ['arr', 'idx'],
    ),
  ]);

  assert.match(php, /peekmajInt__phpurs_exact[\s\S]*?\?\? -1/);
  assert.match(php, /indexmajInt__phpurs_exact[\s\S]*?\?\? -1/);
  assert.match(php, /peekmajUnit__phpurs_exact[\s\S]*?\\count/);
  assert.match(php, /indexmajUnit__phpurs_exact[\s\S]*?\\count/);

  const out = execPhpWithRuntime(
    php,
    `
$GLOBALS['Data_Unit_unit'] = null;
$stInt = (object)["value" => [10, 0, 30]];
$stUnit = (object)["value" => [null, null]];
echo json_encode([
  phpurs_execute_effect(\\Demo\\majDemo_peekmajInt__phpurs_exact($stInt, 1)),
  phpurs_execute_effect(\\Demo\\majDemo_peekmajInt__phpurs_exact($stInt, 5)),
  phpurs_execute_effect(\\Demo\\majDemo_peekmajUnit__phpurs_exact($stUnit, 0)),
  phpurs_execute_effect(\\Demo\\majDemo_peekmajUnit__phpurs_exact($stUnit, 2)),
  \\Demo\\majDemo_indexmajInt__phpurs_exact([10, 0, 30], 1),
  \\Demo\\majDemo_indexmajInt__phpurs_exact([10, 0, 30], -1),
  \\Demo\\majDemo_indexmajUnit__phpurs_exact([null], 0),
  \\Demo\\majDemo_indexmajUnit__phpurs_exact([null], 1),
]);
`,
  );
  assert.equal(out, '[0,-1,1,0,0,-1,1,0]');
});

test('Data.Array.ST.Partial: direct peekImpl/pokeImpl lowering and local STArray unboxing across types', () => {
  const partialCall = (op, args) => new S.UncurriedEffectApp(v(op, 'Data.Array.ST.Partial'), args);

  const unboxedPartial = stRun(
    ebind(
      'arr',
      10,
      stCall('thawImpl', [loc(0)]),
      ebind(
        'v0',
        11,
        partialCall('peekImpl', [lit(0), loc(10, 'arr')]),
        ebind(
          '_',
          12,
          partialCall('pokeImpl', [lit(1), loc(11, 'v0'), loc(10, 'arr')]),
          stCall('unsafeFreezeImpl', [loc(10, 'arr')]),
        ),
      ),
    ),
  );

  const boxedPartial = defer(
    ebind(
      'v',
      20,
      partialCall('peekImpl', [loc(1), loc(0)]),
      ebind('_', 21, partialCall('pokeImpl', [loc(2), loc(20, 'v'), loc(0)]), epure(loc(20, 'v'))),
    ),
  );

  const php = render([
    fn('unboxedPartial', [arrAnyTy], arrAnyTy, unboxedPartial),
    fn('boxedPartial', [anyTy, intTy, intTy], anyTy, boxedPartial),
  ]);

  assert.doesNotMatch(
    php,
    /Data_Array_ST_Partial_(peek|poke)Impl/,
    'Partial peekImpl/pokeImpl lowered directly without FFI closure calls',
  );
  const unboxedSlice = php.slice(
    php.indexOf('function majDemo_unboxedmajPartial__phpurs_exact('),
    php.indexOf('function majDemo_unboxedmajPartial('),
  );
  assert.doesNotMatch(
    unboxedSlice,
    /\(object\)\["value"/,
    'local STArray with Partial ops unboxed',
  );

  const out = execPhpWithRuntime(
    php,
    `
$GLOBALS['Data_Unit_unit'] = 1;
$ints = \\Demo\\majDemo_unboxedmajPartial__phpurs_exact([7, 9]);
$strs = \\Demo\\majDemo_unboxedmajPartial__phpurs_exact(['hi', 'bye']);
$bools = \\Demo\\majDemo_unboxedmajPartial__phpurs_exact([true, false]);
$recs = \\Demo\\majDemo_unboxedmajPartial__phpurs_exact([(object)['k' => 1], (object)['k' => 2]]);
$nums = \\Demo\\majDemo_unboxedmajPartial__phpurs_exact([\\NAN, -0.0]);
$box = (object)['value' => [-0.0, 1.5]];
$got = (\\Demo\\majDemo_boxedmajPartial($box, 0, 1))();
echo json_encode([
  $ints, $strs, $bools, [$recs[0]->k, $recs[1]->k],
  \\is_nan($nums[0]) && \\is_nan($nums[1]),
  $got === 0.0 && \\atan2($got, -1.0) < 0.0,
  $box->value[1] === 0.0 && \\atan2($box->value[1], -1.0) < 0.0,
]);
`,
  );
  assert.equal(out, '[[7,7],["hi","hi"],[true,true],[1,1],true,true,true]');
});
