// Regression tests for ArrayLoops.Unfold and ArrayLoops.Traverse:
// - unfoldrArrayImpl inline deforestation, dynamic callbacks, and direct global step calls
// - traverseArrayImpl (Maybe and Either) inline loops with fail-first semantics.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  v,
  loc,
  lit,
  app,
  abs,
  branch,
  fail,
  nonRec,
  prop,
  ctor,
  sumField,
  justCtor,
  nothingCtor,
  leftCtor,
  rightCtor,
  tupleCtor,
  add,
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
