// Direct lowering of Data.Array.ST intrinsics, EffectBind Maybe deforestation
// (including null/Unit element soundness), and local non-escaping STArray
// unboxing with escape-analysis fallbacks.
// Run after npm run build.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { empty as emptySet } from '../../../output/Data.Set/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const intTy = T.Int.value;
const anyTy = T.Any.value;
const arrIntTy = new T.Array(intTy);
const i = (n) => new S.Lit(new T.LitInt(n));
const arrLit = (xs) => new S.Lit(new T.LitArray(xs));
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
const fn = (name, args, ret, body) =>
  new Tuple(
    name,
    typed(
      new T.Func(args, ret),
      new S.Abs(
        args.map((_, n) => new Tuple(new Just('x' + n), n)),
        typed(ret, body),
      ),
    ),
  );
const stRun = (e) => new S.App(qvar('Control.Monad.ST.Internal', 'run'), [defer(e)]);
const stFor = (lo, hi, pName, pLvl, body) =>
  new S.App(qvar('Control.Monad.ST.Internal', 'for'), [
    lo,
    hi,
    new S.Abs([new Tuple(new Just(pName), pLvl)], defer(body)),
  ]);

const mod = (bindings) => ({
  name: 'Demo',
  bindings: bindings.map((b) => ({ recursive: false, bindings: [b] })),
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

const a0 = local('x0', 0);
const a1 = local('x1', 1);
const arr = local('arr', 10);
const m = local('m', 11);
const idx = local('i', 12);
const cl = local('cl', 13);

const matchMaybe = (mv, onJust, onNothing) =>
  branch(
    [pair(isTag('Just', mv), onJust(val0(mv))), pair(isTag('Nothing', mv), onNothing)],
    new S.Fail('match'),
  );

// 1. Unboxed local STArray: new + pushAll lit + pop (deforested Maybe)
const unboxedLitPop = stRun(
  ebind(
    'arr',
    10,
    qvar('Data.Array.ST', 'new'),
    ebind(
      '_',
      15,
      stCall('pushAllImpl', [arrLit([i(1), i(2), a0]), arr]),
      ebind(
        'm',
        11,
        stCall('popImpl', [justVar, nothingVar, arr]),
        epure(matchMaybe(m, (v) => v, i(-1))),
      ),
    ),
  ),
);

// 2. Unboxed local STArray: pop on empty returns Nothing
const emptyPop = stRun(
  ebind(
    'arr',
    10,
    qvar('Data.Array.ST', 'new'),
    ebind(
      'm',
      11,
      stCall('popImpl', [justVar, nothingVar, arr]),
      epure(matchMaybe(m, (v) => v, i(-99))),
    ),
  ),
);

// 3. Soundness for Unit/null elements: push null, pop/peek/shift MUST hit Just (not Nothing!)
const nullElemSound = stRun(
  ebind(
    'arr',
    10,
    qvar('Data.Array.ST', 'new'),
    ebind(
      '_',
      15,
      stCall('pushImpl', [a0, arr]),
      ebind(
        'm',
        11,
        stCall('peekImpl', [justVar, nothingVar, i(0), arr]),
        epure(matchMaybe(m, () => i(1), i(0))),
      ),
    ),
  ),
);

const nullPopSound = stRun(
  ebind(
    'arr',
    10,
    qvar('Data.Array.ST', 'new'),
    ebind(
      '_',
      15,
      stCall('pushImpl', [a0, arr]),
      ebind(
        'm',
        11,
        stCall('popImpl', [justVar, nothingVar, arr]),
        epure(matchMaybe(m, () => i(1), i(0))),
      ),
    ),
  ),
);

// 4. Unboxed STArray inside inline ST.for loop + poke + freeze + dynamic pushAll + shift + splice + unshiftAll + clone
const forAndOps = stRun(
  ebind(
    'arr',
    10,
    qvar('Data.Array.ST', 'new'),
    ebind(
      '_',
      15,
      stFor(i(0), a0, 'i', 12, stCall('pushImpl', [idx, arr])),
      ebind(
        '_',
        16,
        stCall('pokeImpl', [i(1), i(99), arr]),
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
              stCall('unshiftAllImpl', [arrLit([i(77)]), arr]),
              ebind(
                '_',
                19,
                stCall('spliceImpl', [i(2), i(1), arrLit([i(88)]), arr]),
                ebind(
                  'cl',
                  13,
                  stCall('cloneImpl', [arr]),
                  ebind('_', 20, stCall('pushImpl', [i(555), cl]), stCall('freezeImpl', [arr])),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  ),
);

// 5. COW freeze/thaw immutability check: mutating thawed copy does not mutate input array
const thawMutate = stRun(
  ebind(
    'arr',
    10,
    stCall('thawImpl', [a0]),
    ebind('_', 15, stCall('pokeImpl', [i(0), i(999), arr]), stCall('freezeImpl', [arr])),
  ),
);

// 6. Escaping STArray captured inside a closure MUST stay boxed so mutation inside closure is visible outside!
const escapingClosure = stRun(
  ebind(
    'arr',
    10,
    qvar('Data.Array.ST', 'new'),
    ebind(
      '_',
      15,
      new S.App(
        new S.Abs([new Tuple(new Just('k'), 14)], defer(stCall('pushImpl', [local('k', 14), arr]))),
        [a0],
      ),
      stCall('unsafeFreezeImpl', [arr]),
    ),
  ),
);

// 7. Escaping STArray returned directly MUST stay boxed as (object)["value" => ...]
const escapingReturn = stRun(
  ebind(
    'arr',
    10,
    qvar('Data.Array.ST', 'new'),
    ebind('_', 15, stCall('pushImpl', [a0, arr]), epure(arr)),
  ),
);

// 8. HoistCafs soundness: thawing a pure closed expression into an escaping STArray
//    and mutating it MUST NOT hoist the mutable `(object)["value" => ...]` box to a static CAF!
const closedPureThaw = stRun(
  ebind(
    'arr',
    10,
    stCall('thawImpl', [new S.App(qvar('Data.Array', 'replicate'), [i(3), i(10)])]),
    ebind(
      '_',
      15,
      new S.App(
        new S.Abs([new Tuple(new Just('k'), 14)], defer(stCall('pushImpl', [local('k', 14), arr]))),
        [a0],
      ),
      stCall('unsafeFreezeImpl', [arr]),
    ),
  ),
);

// 9. Data.Array.indexImpl null-safe FlaggedMaybe deforestation (including null elements).
const arrayIndexDeforest = new S.Let(
  new Just('m'),
  11,
  new S.UncurriedApp(qvar('Data.Array', 'indexImpl'), [justVar, nothingVar, a0, a1]),
  matchMaybe(m, (v) => v, i(-1)),
);
const arrayIndexNullSound = new S.Let(
  new Just('m'),
  11,
  new S.UncurriedApp(qvar('Data.Array', 'indexImpl'), [justVar, nothingVar, a0, a1]),
  matchMaybe(m, () => i(1), i(0)),
);

const file = translate([])(
  mod([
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
  ]),
);

const php = printPhpFile(false)('')(file.arities)(file);

// Verify codegen structure: unboxedLitPop must use $__st_u_, \array_push, $__st_ok_, NO stdClass, NO Data_Maybe_Just
const unboxedFnMatch = php.match(/function majDemo_unboxedmajLitmajPop__phpurs_exact[\s\S]*?\n\}/);
assert.ok(unboxedFnMatch, 'unboxedLitPop generated');
assert.match(unboxedFnMatch[0], /\$__st_u_/, 'unboxedLitPop unboxes STArray to local PHP array');
assert.match(
  unboxedFnMatch[0],
  /\\array_push\(/,
  'unboxedLitPop uses array_push for literal pushAll',
);
assert.match(unboxedFnMatch[0], /\$__st_ok_/, 'unboxedLitPop deforests Maybe with boolean flag');
assert.doesNotMatch(unboxedFnMatch[0], /Data_Maybe_Just/, 'unboxedLitPop allocates no Maybe Just');
assert.doesNotMatch(
  unboxedFnMatch[0],
  /\(object\)\["value"/,
  'unboxedLitPop allocates no stdClass box',
);

// Escaping return MUST box STArray
const escRetMatch = php.match(/function majDemo_escapingmajReturn__phpurs_exact[\s\S]*?\n\}/);
assert.ok(escRetMatch, 'escapingReturn generated');
assert.match(
  escRetMatch[0],
  /\(object\)\["value" => \[\]\]/,
  'escapingReturn keeps boxed stdClass',
);

// Escaping closure MUST box STArray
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

const res = spawnSync('php', [], { input: withRuntime(php + '\n' + harness), encoding: 'utf8' });
assert.equal(res.status, 0, `php failed: ${res.stdout}${res.stderr}`);
const out = JSON.parse(res.stdout);

assert.equal(out.unboxedLitPop, 77);
assert.equal(out.emptyPop, -99);
assert.equal(out.nullElemSound, 1, 'peek on null element MUST match Just');
assert.equal(out.nullPopSound, 1, 'pop on null element MUST match Just');
// for 0..3 => [0,1,2], poke 1 99 => [0,99,2], pushAll [10,20] => [0,99,2,10,20],
// shift => [99,2,10,20], unshiftAll [77] => [77,99,2,10,20],
// splice 2 1 [88] => [77,99,88,10,20], clone + push 555 on clone leaves arr unchanged!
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

console.log(
  'st-array-intrinsics: unboxed STArray, FlaggedMaybe (null-safe), COW thaw/freeze and escape fallbacks passed',
);
