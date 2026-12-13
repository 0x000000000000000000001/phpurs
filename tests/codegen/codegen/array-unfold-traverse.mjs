// Regression tests for ArrayLoops.Unfold and ArrayLoops.Traverse:
// - unfoldrArrayImpl inline deforestation, dynamic callbacks, and direct global step calls
// - traverseArrayImpl (Maybe and Either) inline loops with fail-first semantics.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  T,
  v,
  loc,
  lit,
  litNum,
  litStr,
  litBool,
  app,
  abs,
  branch,
  fail,
  nonRec,
  rec,
  prop,
  ctor,
  sumField,
  justCtor,
  nothingCtor,
  leftCtor,
  rightCtor,
  tupleCtor,
  add,
  mulInt,
  subInt,
  gtInt,
  eqInt,
  isTag,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('ArrayLoops.Unfold: lowers inline and dynamic unfoldrArrayImpl loops', () => {
  const fromJustInlined = abs(
    [9],
    branch(
      [[isTag('Just', 'Data.Maybe', loc(9)), sumField(loc(9), 'Just', 'Maybe', 0, 'Data.Maybe')]],
      fail('fromJust'),
    ),
  );
  const unfoldInline = abs(
    [0],
    app(v('unfoldrArrayImpl', 'Data.Unfoldable'), [
      v('isNothing', 'Data.Maybe'),
      fromJustInlined,
      v('fst', 'Data.Tuple'),
      v('snd', 'Data.Tuple'),
      abs(
        [1],
        branch(
          [[gtInt(loc(1), loc(0)), nothingCtor()]],
          justCtor(tupleCtor(loc(1), add(loc(1), lit(1)))),
        ),
      ),
      lit(1),
    ]),
  );
  const unfoldDyn = abs(
    [0, 1],
    app(v('unfoldrArrayImpl', 'Data.Unfoldable'), [
      v('isNothing', 'Data.Maybe'),
      v('fromJust', 'Data.Maybe'),
      v('fst', 'Data.Tuple'),
      v('snd', 'Data.Tuple'),
      loc(0),
      loc(1),
    ]),
  );

  const php = render([nonRec('unfoldInline', unfoldInline), nonRec('unfoldDyn', unfoldDyn)]);
  assert.doesNotMatch(php, /unfoldrmajArraymajImpl/, 'expected unfoldrArrayImpl lowered');

  runPhpWithStubs(
    php,
    `
    $dynStep = fn($n) => $n <= 0 ? \\Data\\Maybe\\Data_Maybe_Nothing::$instance : new \\Data\\Maybe\\Data_Maybe_Just(new \\Data\\Tuple\\Data_Tuple_Tuple($n * 10, $n - 1));
    $got = [
      \\Demo\\majDemo_unfoldmajInline__phpurs_exact(4),
      \\Demo\\majDemo_unfoldmajInline__phpurs_exact(0),
      \\Demo\\majDemo_unfoldmajDyn__phpurs_exact($dynStep, 3),
    ];
    if ($got !== [[1, 2, 3, 4], [], [30, 20, 10]]) {
      throw new \\Exception('mismatch: ' . json_encode($got));
    }
    `,
  );
});

test('ArrayLoops.Unfold: calls top-level global step function directly without closure temp', () => {
  const stepUnfDef = abs(
    [20],
    branch(
      [
        [
          gtInt(loc(20), lit(0)),
          ctor(
            'Just',
            'Data.Maybe',
            [ctor('Tuple', 'Data.Tuple', [loc(20), subInt(loc(20), lit(1))], 'Tuple')],
            'Maybe',
          ),
        ],
      ],
      nothingCtor(),
    ),
  );
  const runUnfoldDef = abs(
    [25],
    app(v('unfoldrArrayImpl', 'Data.Unfoldable'), [
      v('isNothing', 'Data.Maybe'),
      v('fromJust', 'Data.Maybe'),
      v('fst', 'Data.Tuple'),
      v('snd', 'Data.Tuple'),
      v('stepUnf', 'Demo'),
      loc(25),
    ]),
  );

  const php = render([nonRec('stepUnf', stepUnfDef), nonRec('runUnfold', runUnfoldDef)]);
  const unfoldSec = php.slice(
    php.indexOf('function majDemo_runmajUnfold__phpurs_exact'),
    php.indexOf('function majDemo_runmajUnfold('),
  );
  assert.doesNotMatch(
    unfoldSec,
    /__uf_fn_/,
    'Unfold omits closure temp for top-level global step function',
  );
  assert.match(
    unfoldSec,
    /majDemo_stepmajUnf__phpurs_exact/,
    'Unfold calls global step function directly',
  );

  runPhpWithStubs(
    php,
    `
$c = \\Demo\\majDemo_runmajUnfold__phpurs_exact(3);
if ($c !== [3, 2, 1]) { exit(1); }
`,
  );
});

test('ArrayLoops.Traverse: lowers Maybe and Either traverseArrayImpl with fail-first semantics', () => {
  const maybeMap = abs(
    [20, 21],
    branch(
      [
        [
          isTag('Just', 'Data.Maybe', loc(21)),
          justCtor(app(loc(20), [sumField(loc(21), 'Just', 'Maybe', 0, 'Data.Maybe')])),
        ],
      ],
      nothingCtor(),
    ),
  );
  const maybeApply = abs(
    [22, 23],
    branch(
      [
        [
          isTag('Just', 'Data.Maybe', loc(22)),
          branch(
            [
              [
                isTag('Just', 'Data.Maybe', loc(23)),
                justCtor(
                  app(sumField(loc(22), 'Just', 'Maybe', 0, 'Data.Maybe'), [
                    sumField(loc(23), 'Just', 'Maybe', 0, 'Data.Maybe'),
                  ]),
                ),
              ],
            ],
            nothingCtor(),
          ),
        ],
        [isTag('Nothing', 'Data.Maybe', loc(22)), loc(22)],
      ],
      fail('apply'),
    ),
  );
  const travMaybe = abs(
    [0, 1],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      maybeApply,
      maybeMap,
      v('Just', 'Data.Maybe'),
      abs([2], branch([[eqInt(loc(2), loc(0)), nothingCtor()]], justCtor(add(loc(2), lit(1))))),
      loc(1),
    ]),
  );
  const travEither = abs(
    [0, 1],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      prop(v('applyEither', 'Data.Either'), 'apply'),
      prop(v('functorEither', 'Data.Either'), 'map'),
      v('Right', 'Data.Either'),
      abs(
        [2],
        branch([[gtInt(loc(2), loc(0)), leftCtor(loc(2))]], rightCtor(add(loc(2), lit(10)))),
      ),
      loc(1),
    ]),
  );

  const php = render([nonRec('travMaybe', travMaybe), nonRec('travEither', travEither)]);
  assert.doesNotMatch(php, /traversemajArraymajImpl/, 'expected traverseArrayImpl lowered');

  runPhpWithStubs(
    php,
    `
    $mOk = \\Demo\\majDemo_travmajMaybe__phpurs_exact(99, [1, 2, 3]);
    $mFail = \\Demo\\majDemo_travmajMaybe__phpurs_exact(1, [1, 2, 3]);
    $eOk = \\Demo\\majDemo_travmajEither__phpurs_exact(10, [1, 2, 3]);
    $eFail = \\Demo\\majDemo_travmajEither__phpurs_exact(2, [1, 5, 9]);
    $got = [
      $mOk instanceof \\Data\\Maybe\\Data_Maybe_Just ? $mOk->value0 : null,
      $mFail instanceof \\Data\\Maybe\\Data_Maybe_Nothing,
      $eOk instanceof \\Data\\Either\\Data_Either_Right ? $eOk->value0 : null,
      $eFail instanceof \\Data\\Either\\Data_Either_Left ? $eFail->value0 : null,
    ];
    if ($got !== [[2, 3, 4], true, [11, 12, 13], 5]) {
      throw new \\Exception('mismatch: ' . json_encode($got));
    }
    `,
  );
});

test('ArrayLoops.Traverse: lowers Identity and strictly-associative Const monoids, guards floats', () => {
  const op2 = (op, a, b) => new S.PrimOp(new S.Op2(op, a, b));
  const constMap = abs([90, 91], loc(91));

  // 1. Identity traverse over mixed-type records (Int, Number -0.0/NaN, String, Record)
  const travId = abs(
    [0],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      prop(v('applyIdentity', 'Data.Identity'), 'apply'),
      prop(v('functorIdentity', 'Data.Identity'), 'map'),
      v('Identity', 'Data.Identity'),
      abs(
        [1],
        rec([
          ['v', add(prop(loc(1), 'v'), lit(1))],
          ['f', prop(loc(1), 'f')],
        ]),
      ),
      loc(0),
    ]),
  );

  // 2. Const Additive Int (incl. 32-bit overflow!)
  const travIntAdd = abs(
    [0],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      abs([10, 11], add(loc(10), loc(11))),
      constMap,
      abs([12], lit(0)),
      abs([1], loc(1)),
      loc(0),
    ]),
  );

  // 3. Const Multiplicative Int
  const travIntMul = abs(
    [0],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      abs([10, 11], mulInt(loc(10), loc(11))),
      constMap,
      abs([12], lit(1)),
      abs([1], loc(1)),
      loc(0),
    ]),
  );

  // 4. Const String append
  const travStr = abs(
    [0],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      abs([10, 11], op2(S.OpStringAppend.value, loc(10), loc(11))),
      constMap,
      abs([12], litStr('')),
      abs([1], loc(1)),
      loc(0),
    ]),
  );

  // 5. Const Conj Boolean & Disj Boolean (strict left-to-right fold)
  const travConj = abs(
    [0],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      abs([10, 11], op2(S.OpBooleanAnd.value, loc(10), loc(11))),
      constMap,
      abs([12], litBool(true)),
      abs([1], loc(1)),
      loc(0),
    ]),
  );
  const travDisj = abs(
    [0],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      abs([10, 11], op2(S.OpBooleanOr.value, loc(10), loc(11))),
      constMap,
      abs([12], litBool(false)),
      abs([1], loc(1)),
      loc(0),
    ]),
  );

  // 6. NEGATIVE GUARD: Const Additive Number (IEEE-754 float addition is NOT associative!)
  //    Must NOT be lowered to TravConstMonoid (keeps traverseArrayImpl call).
  const travFloatAdd = abs(
    [0],
    app(v('traverseArrayImpl', 'Data.Traversable'), [
      abs([10, 11], op2(new S.OpNumberNum(S.OpAdd.value), loc(10), loc(11))),
      constMap,
      abs([12], litNum(0.0)),
      abs([1], loc(1)),
      loc(0),
    ]),
  );

  const php = render([
    nonRec('travId', travId),
    nonRec('travIntAdd', travIntAdd),
    nonRec('travIntMul', travIntMul),
    nonRec('travStr', travStr),
    nonRec('travConj', travConj),
    nonRec('travDisj', travDisj),
    nonRec('travFloatAdd', travFloatAdd),
  ]);

  const loweredSec = php.slice(0, php.indexOf('// Demo_travFloatAdd'));
  assert.doesNotMatch(
    loweredSec,
    /traverseArrayImpl|traversemajArraymajImpl/,
    'Identity and associative Const monoids lowered',
  );

  const floatSec = php.slice(php.indexOf('// Demo_travFloatAdd'));
  assert.match(
    floatSec,
    /traverseArrayImpl/,
    'IEEE-754 float Const monoid deliberately NOT reassociated',
  );

  runPhpWithStubs(
    php,
    `
$idOut = \\Demo\\majDemo_travmajId__phpurs_exact([(object)['v' => 1, 'f' => -0.0], (object)['v' => 2, 'f' => NAN]]);
if ($idOut[0]->v !== 2 || fdiv(1.0, $idOut[0]->f) !== -INF || $idOut[1]->v !== 3 || !is_nan($idOut[1]->f)) {
  throw new \\Exception('travId mismatch');
}
// Int addition and 32-bit Int multiplication wrapping in Const monoids
if (\\Demo\\majDemo_travmajIntmajAdd__phpurs_exact([10, -3, 35]) !== 42) throw new \\Exception('intAdd');
if (\\Demo\\majDemo_travmajIntmajAdd__phpurs_exact([]) !== 0) throw new \\Exception('intAdd empty');
if (\\Demo\\majDemo_travmajIntmajMul__phpurs_exact([2, 3, 7]) !== 42) throw new \\Exception('intMul');
if (\\Demo\\majDemo_travmajIntmajMul__phpurs_exact([65536, 65536]) !== 0) throw new \\Exception('intMul wrap');
if (\\Demo\\majDemo_travmajIntmajMul__phpurs_exact([]) !== 1) throw new \\Exception('intMul empty');
if (\\Demo\\majDemo_travmajStr__phpurs_exact(['a', 'é', '😀']) !== 'aé😀') throw new \\Exception('str');
if (\\Demo\\majDemo_travmajStr__phpurs_exact([]) !== '') throw new \\Exception('str empty');
if (\\Demo\\majDemo_travmajConj__phpurs_exact([true, true]) !== true || \\Demo\\majDemo_travmajConj__phpurs_exact([true, false]) !== false || \\Demo\\majDemo_travmajConj__phpurs_exact([]) !== true) {
  throw new \\Exception('conj');
}
if (\\Demo\\majDemo_travmajDisj__phpurs_exact([false, true]) !== true || \\Demo\\majDemo_travmajDisj__phpurs_exact([false, false]) !== false || \\Demo\\majDemo_travmajDisj__phpurs_exact([]) !== false) {
  throw new \\Exception('disj');
}
`,
  );
});
