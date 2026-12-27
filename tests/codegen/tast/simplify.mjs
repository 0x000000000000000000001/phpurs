// Regression tests for the Simplify TAST pass: Branch-App commutation, record/ctor
// scalarization, composeImpl, empty-string checks, Lazy fusion guards, saturated
// LetRec uncurrying, case-of-case, join-point inlining, Effects, Hoist, Branches,
// and PartialHof. (OrdDeforest tests live in simplify-ord.mjs.)
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Just,
  Tuple,
  v,
  loc,
  lit,
  litStr,
  litBool,
  app,
  uapp,
  abs,
  let_,
  letRec,
  branch,
  fail,
  ebind,
  epure,
  defer,
  nonRec,
  recGroup,
  rec,
  prop,
  ctor,
  productField,
  sumField,
  tupleCtor,
  tupleField,
  add,
  subInt,
  mulInt,
  modInt,
  lt,
  gte,
  eqInt,
  isTag,
  render,
  runPhp,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('Simplify: Branch-App commutation, record scalar replacement, and saturated composeImpl', () => {
  const branchApp = new Tuple(
    'branchApp',
    abs(
      [0],
      app(
        branch(
          [[lt(loc(0), lit(0)), abs([1], add(loc(1), lit(10)))]],
          abs([1], add(loc(1), lit(20))),
        ),
        [loc(0)],
      ),
    ),
  );
  const recordElim = new Tuple(
    'recordElim',
    abs(
      [0],
      let_(
        1,
        rec([
          ['a', add(loc(0), lit(1))],
          ['b', add(loc(0), lit(2))],
        ]),
        add(prop(loc(1, 'r'), 'a'), prop(loc(1, 'r'), 'b')),
        'r',
      ),
    ),
  );
  const composeBeta = new Tuple(
    'composeBeta',
    abs(
      [0],
      app(v('composeImpl', 'Control.Semigroupoid'), [
        abs([1], add(loc(1), lit(5))),
        abs([2], add(loc(2), lit(7))),
        loc(0),
      ]),
    ),
  );

  const php = render([{ recursive: false, bindings: [branchApp, recordElim, composeBeta] }]);
  assert.doesNotMatch(php, /composeImpl/, 'saturated composeImpl reduced and beta-inlined');
  assert.doesNotMatch(php, /\(object\)\["a" =>/, 'non-escaping record Let scalar-replaced');

  runPhp(
    php,
    `
if (\\Demo\\majDemo_branchmajApp(-3) !== 7 || \\Demo\\majDemo_branchmajApp(4) !== 24) throw new \\Exception('branchApp');
if (\\Demo\\majDemo_recordmajElim(10) !== 23) throw new \\Exception('recordElim');
if (\\Demo\\majDemo_composemajBeta(3) !== 15) throw new \\Exception('composeBeta');
`,
  );
});

test('Simplify.Compose: eta-expands point-free pure combinator compositions', () => {
  const mkArr = abs([0], loc(0));
  const sumComposed = app(v('composeImpl', 'Control.Semigroupoid'), [
    app(v('foldlArray', 'Data.Foldable'), [abs([0, 1], add(loc(0), loc(1))), lit(0)]),
    v('mkArr', 'Demo'),
  ]);
  const php = render([nonRec('mkArr', mkArr), nonRec('sumComposed', sumComposed)]);
  assert.match(
    php,
    /function majDemo_summajComposed__phpurs_exact\(/,
    'expected compose(foldlArray) eta-expanded to direct fn',
  );
  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_summajComposed__phpurs_exact([10, 20, 30]) !== 60) throw new \\Exception('sumComposed');
if (\\Demo\\majDemo_summajComposed__phpurs_exact([]) !== 0) throw new \\Exception('sumComposed empty');
`,
  );
});

test('Simplify: CtorSaturated Let scalarization, empty-string length, and Data.Lazy fusion guards', () => {
  const mkDefer = (body) => app(v('defer', 'Data.Lazy'), [abs([99], body)]);
  const force = (e) => app(v('force', 'Data.Lazy'), [e]);

  const forceDefer = new Tuple(
    'forceDefer',
    abs(
      [0],
      app(v('force', 'Data.Lazy'), [app(v('defer', 'Data.Lazy'), [abs([1], add(loc(0), lit(7)))])]),
    ),
  );
  const ctorElim = new Tuple(
    'ctorElim',
    abs(
      [0],
      let_(
        1,
        ctor('Tuple', 'Data.Tuple', [add(loc(0), lit(1)), add(loc(0), lit(2))]),
        add(tupleField(loc(1, 't'), 0), tupleField(loc(1, 't'), 1)),
        't',
      ),
    ),
  );
  const isEmptyStr = new Tuple(
    'isEmptyStr',
    abs([0], eqInt(app(v('length', 'Data.String.CodeUnits'), [loc(0)]), lit(0))),
  );
  // Single-use Lazy chain fuses into a single Phpurs_Lazy allocation.
  const lazyFused = new Tuple(
    'lazyFused',
    abs(
      [0],
      let_(
        1,
        mkDefer(add(loc(0), lit(1))),
        let_(
          2,
          mkDefer(mulInt(force(loc(1, 'l1')), lit(3))),
          mkDefer(add(force(loc(2, 'l2')), lit(5))),
          'l2',
        ),
        'l1',
      ),
    ),
  );
  // Multi-force must NOT fuse (must preserve single evaluation).
  const lazyMulti = new Tuple(
    'lazyMulti',
    abs(
      [0],
      let_(1, mkDefer(app(loc(0), [lit(1)])), add(force(loc(1, 'l1')), force(loc(1, 'l1'))), 'l1'),
    ),
  );
  // Force inside an ordinary lambda must NOT fuse (must memoize across calls).
  const lazyInLam = new Tuple(
    'lazyInLam',
    abs(
      [0],
      let_(1, mkDefer(app(loc(0), [lit(1)])), abs([2], add(force(loc(1, 'l1')), loc(2))), 'l1'),
    ),
  );

  const php = render([
    {
      recursive: false,
      bindings: [forceDefer, ctorElim, isEmptyStr, lazyFused, lazyMulti, lazyInLam],
    },
  ]);

  const forceDeferSec = php.slice(
    php.indexOf('// Demo_forceDefer'),
    php.indexOf('// Demo_ctorElim'),
  );
  const ctorElimSec = php.slice(php.indexOf('// Demo_ctorElim'), php.indexOf('// Demo_isEmptyStr'));
  const isEmptyStrSec = php.slice(
    php.indexOf('// Demo_isEmptyStr'),
    php.indexOf('// Demo_lazyFused'),
  );
  const lazyFusedSec = php.slice(
    php.indexOf('// Demo_lazyFused'),
    php.indexOf('// Demo_lazyMulti'),
  );

  assert.doesNotMatch(forceDeferSec, /Phpurs_Lazy/, 'force (defer ...) eliminated completely');
  assert.doesNotMatch(
    ctorElimSec,
    /Data_Tuple_Tuple/,
    'non-escaping CtorSaturated Let scalar-replaced',
  );
  assert.match(isEmptyStrSec, /=== ""/, 'CodeUnits.length s == 0 simplified to s === ""');
  assert.equal(
    (lazyFusedSec.match(/new \\Data\\Lazy\\Phpurs_Lazy/g) || []).length,
    1,
    '3-stage single-use Lazy chain fused into 1 Phpurs_Lazy',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_forcemajDefer(5) !== 12) throw new \\Exception('forceDefer');
if (\\Demo\\majDemo_ctormajElim(10) !== 23) throw new \\Exception('ctorElim');
if (\\Demo\\majDemo_ismajEmptymajStr('') !== true || \\Demo\\majDemo_ismajEmptymajStr('x') !== false) throw new \\Exception('isEmptyStr');
$lz = \\Demo\\majDemo_lazymajFused(10);
if ($lz->force() !== 38 || $lz->force() !== 38) throw new \\Exception('lazyFused');
$calls = 0;
$tick = static function($_) use (&$calls) { $calls++; return 7; };
if (\\Demo\\majDemo_lazymajMulti($tick) !== 14 || $calls !== 1) throw new \\Exception("lazyMulti calls=$calls");
$calls2 = 0;
$tick2 = static function($_) use (&$calls2) { $calls2++; return 10; };
$fn = \\Demo\\majDemo_lazymajInmajLam($tick2);
if ($fn(1) !== 11 || $fn(2) !== 12 || $calls2 !== 1) throw new \\Exception("lazyInLam calls=$calls2");
`,
  );
});

test('Simplify: saturated LetRec uncurrying, partial-app inlining, and case-of-case deforestation', () => {
  const fldEither = (e, ctorName, i) => sumField(e, ctorName, 'Either', i, 'Data.Either');
  const helper3 = new Tuple('helper3', abs([0, 1, 2], add(add(loc(0), loc(1)), loc(2))));

  const uncurryRec = new Tuple(
    'uncurryRec',
    abs(
      [0],
      letRec(
        1,
        [
          [
            'loop',
            abs(
              [2],
              let_(
                3,
                app(v('helper3'), [lit(10)]),
                let_(
                  4,
                  abs([5, 6], app(loc(3, 'h'), [loc(5), loc(6)])),
                  abs(
                    [7, 8],
                    branch(
                      [[lt(loc(2), lit(1)), app(loc(4, 'step'), [loc(7), loc(8)])]],
                      app(loc(1, 'loop'), [subInt(loc(2), lit(1)), add(loc(7), loc(2)), loc(8)]),
                    ),
                  ),
                  'step',
                ),
                'h',
              ),
            ),
          ],
        ],
        abs([9, 10], app(loc(1, 'loop'), [loc(0), loc(9), loc(10)])),
      ),
    ),
  );

  const caseOfCase = new Tuple(
    'caseOfCase',
    abs(
      [0],
      let_(
        1,
        branch(
          [[lt(loc(0), lit(0)), ctor('Left', 'Data.Either', [loc(0)])]],
          ctor('Right', 'Data.Either', [add(loc(0), lit(1))]),
        ),
        branch(
          [
            [
              isTag('Left', 'Data.Either', loc(1, 'e1')),
              ctor('Left', 'Data.Either', [fldEither(loc(1, 'e1'), 'Left', 0)]),
            ],
            [
              isTag('Right', 'Data.Either', loc(1, 'e1')),
              ctor('Right', 'Data.Either', [mulInt(fldEither(loc(1, 'e1'), 'Right', 0), lit(2))]),
            ],
          ],
          fail('unreachable'),
        ),
        'e1',
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [helper3, uncurryRec, caseOfCase] }]);

  assert.match(
    php,
    /tco_loop_loop_/,
    'saturated LetRec uncurried, inlined step/helper3 partial app, and lowered to flat TCO loop',
  );
  assert.match(
    php,
    /majDemo_uncurrymajRec__phpurs_exact\(\$x0_0, \$x9_\d+, \$x10_\d+\)/,
    'outer wrapper flattened to arity 3',
  );
  assert.doesNotMatch(
    php.slice(php.indexOf('// Demo_caseOfCase')),
    /instanceof \\Data\\Either\\Data_Either_Right/,
    'case-of-case deforested intermediate Either match',
  );

  runPhpWithStubs(
    php,
    `
// uncurryRec(4, 1, 2) = 10 + (1 + 4+3+2+1) + 2 = 23
if (\\Demo\\majDemo_uncurrymajRec(4, 1, 2) !== 23) throw new \\Exception('uncurryRec');
$cNeg = \\Demo\\majDemo_casemajOfmajCase(-3);
$cPos = \\Demo\\majDemo_casemajOfmajCase(5);
if (!($cNeg instanceof \\Data\\Either\\Data_Either_Left) || $cNeg->value0 !== -3) throw new \\Exception('caseOfCase Left');
if (!($cPos instanceof \\Data\\Either\\Data_Either_Right) || $cPos->value0 !== 12) throw new \\Exception('caseOfCase Right');
`,
  );
});

test('Simplify.JoinPoint: join-point lambda inlining, shadowing guard, deferred-loop guard, and use-count budget', () => {
  const joinInline = new Tuple(
    'joinInline',
    abs(
      [0, 1],
      let_(
        2,
        abs([3, 4], add(mulInt(loc(3), loc(1)), loc(4))),
        branch(
          [
            [lt(loc(0), lit(0)), app(loc(2, 'join'), [subInt(lit(0), loc(0)), lit(1)])],
            [eqInt(loc(0), lit(0)), lit(99)],
          ],
          app(loc(2, 'join'), [loc(0), lit(2)]),
        ),
        'join',
      ),
    ),
  );

  const joinUncurried = new Tuple(
    'joinUncurried',
    abs(
      [0, 1],
      let_(
        2,
        new S.UncurriedAbs(
          [new Tuple(new Just('a'), 3), new Tuple(new Just('b'), 4)],
          add(mulInt(loc(3, 'a'), loc(1)), loc(4, 'b')),
        ),
        branch(
          [[lt(loc(0), lit(0)), uapp(loc(2, 'ujoin'), [subInt(lit(0), loc(0)), lit(3)])]],
          uapp(loc(2, 'ujoin'), [loc(0), lit(4)]),
        ),
        'ujoin',
      ),
    ),
  );

  const joinMany = new Tuple(
    'joinMany',
    abs(
      [0, 1],
      let_(
        2,
        abs([3, 4], add(mulInt(loc(3), loc(1)), loc(4))),
        branch(
          [
            [eqInt(loc(0), lit(0)), app(loc(2, 'join'), [lit(1), lit(1)])],
            [eqInt(loc(0), lit(1)), app(loc(2, 'join'), [lit(2), lit(2)])],
            [eqInt(loc(0), lit(2)), app(loc(2, 'join'), [lit(3), lit(3)])],
          ],
          app(loc(2, 'join'), [loc(0), lit(4)]),
        ),
        'join',
      ),
    ),
  );

  const joinShadow = new Tuple(
    'joinShadow',
    abs(
      [0, 1],
      let_(
        2,
        abs([3], add(loc(3), loc(1))),
        branch(
          [[lt(loc(0), lit(0)), let_(1, lit(100), app(loc(2, 'join'), [loc(1, 'sh')]), 'sh')]],
          app(loc(2, 'join'), [loc(0)]),
        ),
        'join',
      ),
    ),
  );

  const joinDeferredLoop = new Tuple(
    'joinDeferredLoop',
    abs(
      [0],
      defer(
        let_(
          1,
          abs(
            [2],
            defer(
              branch(
                [[lt(loc(2), lit(1)), epure(ctor('Done', 'Control.Monad.Rec.Class', [loc(2)]))]],
                epure(ctor('Loop', 'Control.Monad.Rec.Class', [subInt(loc(2), lit(1))])),
              ),
            ),
          ),
          ebind(
            'v0',
            3,
            app(loc(1, 'step'), [loc(0)]),
            ebind(
              'r',
              4,
              new S.PrimEffect(new S.EffectRefNew(loc(3, 'v0'))),
              ebind(
                'u',
                5,
                app(v('untilE', 'Effect'), [
                  defer(
                    ebind(
                      'cur',
                      6,
                      new S.PrimEffect(new S.EffectRefRead(loc(4, 'r'))),
                      branch(
                        [
                          [
                            isTag('Loop', 'Control.Monad.Rec.Class', loc(6, 'cur')),
                            ebind(
                              'nxt',
                              7,
                              app(loc(1, 'step'), [
                                sumField(
                                  loc(6, 'cur'),
                                  'Loop',
                                  'Step',
                                  0,
                                  'Control.Monad.Rec.Class',
                                ),
                              ]),
                              ebind(
                                'w',
                                8,
                                new S.PrimEffect(new S.EffectRefWrite(loc(4, 'r'), loc(7, 'nxt'))),
                                epure(litBool(false)),
                              ),
                            ),
                          ],
                          [
                            isTag('Done', 'Control.Monad.Rec.Class', loc(6, 'cur')),
                            epure(litBool(true)),
                          ],
                        ],
                        fail('unreachable'),
                      ),
                    ),
                  ),
                ]),
                ebind(
                  'fin',
                  9,
                  new S.PrimEffect(new S.EffectRefRead(loc(4, 'r'))),
                  epure(
                    branch(
                      [
                        [
                          isTag('Done', 'Control.Monad.Rec.Class', loc(9, 'fin')),
                          sumField(loc(9, 'fin'), 'Done', 'Step', 0, 'Control.Monad.Rec.Class'),
                        ],
                      ],
                      fail('unreachable'),
                    ),
                  ),
                ),
              ),
            ),
          ),
          'step',
        ),
      ),
    ),
  );

  const php = render([
    {
      recursive: false,
      bindings: [joinInline, joinUncurried, joinMany, joinShadow, joinDeferredLoop],
    },
  ]);
  const sec = (name) =>
    php.slice(
      php.indexOf(`function majDemo_${name}__phpurs_exact`),
      php.indexOf(`function majDemo_${name}(`),
    );

  assert.doesNotMatch(
    sec('joinmajInline'),
    /function\(/,
    '2-use join lambda inlined without closure',
  );
  assert.doesNotMatch(
    sec('joinmajUncurried'),
    /function\(/,
    '2-use UncurriedAbs join lambda inlined without closure',
  );
  assert.match(
    sec('joinmajMany'),
    /___phpurs_lift_.*_join\(/,
    '4-use join lambda exceeds JoinPoint inline budget and lifts to a private worker without closure',
  );
  assert.doesNotMatch(
    sec('joinmajMany'),
    /function\(/,
    '4-use lifted join lambda allocates zero PHP closures',
  );
  assert.match(
    sec('joinmajShadow'),
    /function\(/,
    'shadowed free var prevents unsound join inlining',
  );
  const effStart = php.indexOf('function majDemo_joinmajDeferredmajLoop__phpurs_eff(');
  const effSec = php.slice(effStart, php.indexOf('\n}\n', effStart) + 2);
  assert.match(
    effSec,
    /tco_eff_loop_/,
    '2-use tailRecM step lambda inside EffectDefer is preserved for TailRec lowering',
  );
  assert.doesNotMatch(
    effSec,
    /Control_Monad_Rec_Class_(Loop|Done)/,
    'deforested tailRecM loop allocates zero Loop/Done objects',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_joinmajInline(-3, 5) !== 16) throw new \\Exception('joinInline neg');
if (\\Demo\\majDemo_joinmajInline(0, 5) !== 99) throw new \\Exception('joinInline zero');
if (\\Demo\\majDemo_joinmajInline(4, 5) !== 22) throw new \\Exception('joinInline pos');
if (\\Demo\\majDemo_joinmajUncurried(-3, 5) !== 18 || \\Demo\\majDemo_joinmajUncurried(4, 5) !== 24) throw new \\Exception('joinUncurried');
if (\\Demo\\majDemo_joinmajMany(0, 10) !== 11 || \\Demo\\majDemo_joinmajMany(5, 10) !== 54) throw new \\Exception('joinMany');
if (\\Demo\\majDemo_joinmajShadow(-2, 10) !== 110 || \\Demo\\majDemo_joinmajShadow(3, 10) !== 13) throw new \\Exception('joinShadow');
$GLOBALS['Data_Unit_unit'] = null;
if (\\phpurs_execute_effect(\\Demo\\majDemo_joinmajDeferredmajLoop(5)) !== 0) throw new \\Exception('joinDeferredLoop');
`,
  );
});

test('Simplify.Effects: transformer dictionary lowering and branch Tuple projection push', () => {
  const stateStep = abs(
    [0, 1],
    ebind(
      'x2',
      2,
      branch(
        [
          [
            eqInt(modInt(loc(0), lit(2)), lit(0)),
            app(
              prop(
                app(v('monadStateStateT', 'Control.Monad.State.Trans'), [
                  v('monadEffect', 'Effect'),
                ]),
                'state',
              ),
              [abs([3], tupleCtor(lit(0), add(loc(3), loc(0)))), loc(1)],
            ),
          ],
        ],
        epure(tupleCtor(lit(0), add(loc(1), lit(1)))),
      ),
      epure(tupleField(loc(2), 1)),
    ),
  );
  const php = render([nonRec('stateStep', stateStep)]);
  assert.doesNotMatch(php, /monadStateStateT/, 'expected StateT dict call lowered');
  assert.doesNotMatch(php, /Data_Tuple_Tuple/, 'expected branch Tuple projection pushed');

  runPhpWithStubs(
    php,
    `
    $GLOBALS['Data_Unit_unit'] = null;
    $got = [
      \\phpurs_execute_effect(\\Demo\\majDemo_statemajStep__phpurs_exact(4, 10)),
      \\phpurs_execute_effect(\\Demo\\majDemo_statemajStep__phpurs_exact(3, 10)),
    ];
    if ($got !== [14, 11]) { throw new \\Exception('mismatch: ' . json_encode($got)); }
    `,
  );
});

test('Simplify.Hoist: Var-call constructor inlining and recursive uniform-Abs TCO arity float', () => {
  const recRun = abs(
    [0, 1],
    branch(
      [[gte(loc(0), lit(5)), abs([2], loc(2))]],
      let_(
        3,
        uapp(v('indexImpl', 'Data.Array'), [
          v('Just', 'Data.Maybe'),
          v('Nothing', 'Data.Maybe'),
          loc(1),
          loc(0),
        ]),
        branch(
          [
            [
              isTag('Just', 'Data.Maybe', loc(3)),
              abs(
                [4],
                app(app(v('recRun', 'Demo'), [add(loc(0), lit(1)), loc(1)]), [
                  add(loc(4), sumField(loc(3), 'Just', 'Maybe', 0, 'Data.Maybe')),
                ]),
              ),
            ],
            [isTag('Nothing', 'Data.Maybe', loc(3)), abs([5], loc(5))],
          ],
          fail('partial'),
        ),
      ),
    ),
  );
  const mkErr = abs([0], let_(1, v('Left', 'Data.Either'), app(loc(1), [loc(0)])));
  const php = render([recGroup('recRun', recRun), nonRec('mkErr', mkErr)]);
  assert.match(php, /tco_loop_Demo_recRun/, 'expected recRun floated to 3-arg TCO loop');
  assert.match(php, /new \\Data\\Either\\Data_Either_Left\(/, 'expected Left var call inlined');

  runPhpWithStubs(
    php,
    `
    $got = [
      \\Demo\\majDemo_recmajRun__phpurs_exact(0, [2, 3, 5, 7, 11], 100),
      \\Demo\\majDemo_recmajRun__phpurs_exact(0, [2, 3], 100),
      (\\Demo\\majDemo_mkmajErr__phpurs_exact("boom"))->value0,
    ];
    if ($got !== [128, 105, 'boom']) { throw new \\Exception('mismatch: ' . json_encode($got)); }
    `,
  );
});

test('Simplify.Branches: identity 2-ctor Either branch collapse', () => {
  const idEither = abs(
    [0],
    branch(
      [
        [isTag('Left', 'Data.Either', loc(0)), loc(0)],
        [isTag('Right', 'Data.Either', loc(0)), loc(0)],
      ],
      fail('exhaust'),
    ),
  );
  const php = render([nonRec('idEither', idEither)]);
  assert.doesNotMatch(php, /Data_Either_Left/, 'expected identity Either branch collapsed');
  runPhpWithStubs(
    php,
    `if (\\Demo\\majDemo_idmajEither__phpurs_exact("ok") !== "ok") throw new Exception("id");`,
  );
});

test('Simplify.PartialHof: specializes top-level HOFs into direct native functions', () => {
  const incDef = abs([1], add(loc(1), lit(1)));
  const stepWithDef = abs(
    [2, 3, 4],
    letRec(
      5,
      [
        [
          'go',
          abs(
            [6],
            branch(
              [
                [
                  isTag('Step', 'Demo', loc(6)),
                  app(loc(3), [
                    productField(loc(6), 'Step', 0, 'Demo'),
                    app(loc(2), [productField(loc(6), 'Step', 0, 'Demo')]),
                  ]),
                ],
                [isTag('Done', 'Demo', loc(6)), app(loc(4), [lit(0)])],
              ],
              fail('Failed pattern match'),
            ),
          ),
        ],
      ],
      loc(5, 'go'),
    ),
  );
  const stepAscDef = app(v('stepWith', 'Demo'), [
    v('inc', 'Demo'),
    abs([10, 11], add(loc(10), loc(11))),
    abs([12], lit(7)),
  ]);
  const php = render(
    [nonRec('inc', incDef), nonRec('stepWith', stepWithDef), nonRec('stepAsc', stepAscDef)],
    {
      dataDecls: [
        {
          name: 'Iter',
          vars: [],
          constructors: [
            { name: 'Done', fields: [] },
            { name: 'Step', fields: [{}] },
          ],
        },
      ],
    },
  );
  assert.match(
    php,
    /function majDemo_stepmajAsc__phpurs_exact/,
    'PartialHof turns stepAsc into direct native function',
  );
  const stepAscSec = php.slice(
    php.indexOf('function majDemo_stepmajAsc__phpurs_exact'),
    php.indexOf('function majDemo_stepmajAsc('),
  );
  assert.doesNotMatch(stepAscSec, /stepWith/, 'stepAsc no longer calls stepWith');
  assert.match(stepAscSec, /majDemo_inc__phpurs_exact/, 'stepAsc calls inc directly');
  runPhpWithStubs(
    php,
    `
$a = \\Demo\\majDemo_stepmajAsc__phpurs_exact(new \\Demo\\Demo_Step(10));
$b = \\Demo\\majDemo_stepmajAsc__phpurs_exact(\\Demo\\Demo_Done::$instance);
if ($a !== 21 || $b !== 7) { exit(1); }
`,
  );
});

test('Simplify.Effects: lowers Effect/Identity dictionary calls and sinks Let-bound EffectPure/EffectBind', () => {
  const effDictChain = abs(
    [0, 1],
    let_(
      2,
      defer(
        app(prop(v('applicativeEffect', 'Effect'), 'pure'), [
          rec([
            ['n', add(loc(0), lit(1))],
            ['s', loc(1)],
          ]),
        ]),
      ),
      app(prop(v('bindEffect', 'Effect'), 'bind'), [
        loc(2),
        abs(
          [3],
          app(prop(v('functorEffect', 'Effect'), 'map'), [
            abs(
              [4],
              rec([
                ['n', mulInt(loc(4), lit(2))],
                ['s', prop(loc(3), 's')],
              ]),
            ),
            app(v('pureE', 'Effect'), [prop(loc(3), 'n')]),
          ]),
        ),
      ]),
    ),
  );
  const idDictChain = abs(
    [0],
    app(prop(v('bindIdentity', 'Data.Identity'), 'bind'), [
      app(prop(v('applicativeIdentity', 'Data.Identity'), 'pure'), [loc(0)]),
      abs(
        [1],
        app(prop(v('functorIdentity', 'Data.Identity'), 'map'), [
          abs([2], add(loc(2), lit(5))),
          loc(1),
        ]),
      ),
    ]),
  );
  const php = render([nonRec('effDictChain', effDictChain), nonRec('idDictChain', idDictChain)]);
  assert.doesNotMatch(php, /applicativeEffect|bindEffect|functorEffect/, 'Effect dicts eliminated');
  assert.doesNotMatch(
    php,
    /applicativeIdentity|bindIdentity|functorIdentity/,
    'Identity dicts eliminated',
  );
  assert.doesNotMatch(php, /Effect_pureE/, 'Effect.pureE eliminated');

  runPhpWithStubs(
    php,
    `
$GLOBALS['Data_Unit_unit'] = null;
$e = \\phpurs_execute_effect(\\Demo\\majDemo_effmajDictmajChain__phpurs_exact(20, 'ok'));
$i = \\Demo\\majDemo_idmajDictmajChain__phpurs_exact(7);
if ($e->n !== 42 || $e->s !== 'ok' || $i !== 12) {
  throw new \\Exception('dict chain mismatch: ' . json_encode([$e, $i]));
}
`,
  );
});

test('Simplify.Compose: eliminates Unsafe.Coerce.unsafeCoerce and Safe.Coerce.coerce identity across types with module and purity guards', () => {
  const passFn = abs([0], loc(0));
  const leftUnsafe = app(v('composeImpl', 'Control.Semigroupoid'), [
    v('unsafeCoerce', 'Unsafe.Coerce'),
    v('passFn', 'Demo'),
  ]);
  const rightUnsafe = app(v('composeImpl', 'Control.Semigroupoid'), [
    v('passFn', 'Demo'),
    v('unsafeCoerce', 'Unsafe.Coerce'),
  ]);
  const satSafe = abs(
    [0],
    app(v('composeImpl', 'Control.Semigroupoid'), [
      app(v('coerce', 'Safe.Coerce'), [rec([])]),
      v('passFn', 'Demo'),
      loc(0),
    ]),
  );
  const binSafe = app(v('composeImpl', 'Control.Semigroupoid'), [
    v('passFn', 'Demo'),
    app(v('coerce', 'Safe.Coerce'), [rec([])]),
  ]);
  // Binary compose with a non-atomic dict argument to Safe.Coerce.coerce is NOT
  // elided by Compose.purs (leaves the composition wrapper instead of collapsing
  // directly to passFn like binSafe).
  const impureSafe = app(v('composeImpl', 'Control.Semigroupoid'), [
    app(v('coerce', 'Safe.Coerce'), [app(v('mkDict', 'App.Impure'), [lit(1)])]),
    v('passFn', 'Demo'),
  ]);

  const php = render([
    nonRec('passFn', passFn),
    nonRec('leftUnsafe', leftUnsafe),
    nonRec('rightUnsafe', rightUnsafe),
    nonRec('satSafe', satSafe),
    nonRec('binSafe', binSafe),
    nonRec('impureSafe', impureSafe),
  ]);

  const sec = (name, next) =>
    php.slice(php.indexOf(`// Demo_${name}`), next ? php.indexOf(`// Demo_${next}`) : undefined);
  assert.doesNotMatch(sec('leftUnsafe', 'rightUnsafe'), /unsafeCoerce|composeImpl/);
  assert.doesNotMatch(sec('rightUnsafe', 'satSafe'), /unsafeCoerce|composeImpl/);
  assert.doesNotMatch(sec('satSafe', 'binSafe'), /Safe_Coerce_coerce|composeImpl/);
  assert.doesNotMatch(sec('binSafe', 'impureSafe'), /Safe_Coerce_coerce|composeImpl/);
  assert.doesNotMatch(sec('binSafe', 'impureSafe'), /\$__cmp_f_/, 'pure coerce elided in compose');
  assert.match(
    sec('impureSafe', null),
    /\$__cmp_f_/,
    'non-atomic coerce dict not elided by Compose',
  );

  // Module self-guard: Unsafe.Coerce and Safe.Coerce must not elide their own definitions.
  const selfUnsafePhp = render(
    [
      nonRec(
        'selfComp',
        app(v('composeImpl', 'Control.Semigroupoid'), [
          v('unsafeCoerce', 'Unsafe.Coerce'),
          abs([0], loc(0)),
        ]),
      ),
    ],
    { name: 'Unsafe.Coerce' },
  );
  assert.match(
    selfUnsafePhp,
    /Unsafe_Coerce_unsafeCoerce/,
    'Unsafe.Coerce module preserves reference to unsafeCoerce',
  );
  const selfSafePhp = render(
    [
      nonRec(
        'selfComp',
        app(v('composeImpl', 'Control.Semigroupoid'), [
          app(v('coerce', 'Safe.Coerce'), [rec([])]),
          abs([0], loc(0)),
        ]),
      ),
    ],
    { name: 'Safe.Coerce' },
  );
  assert.match(
    selfSafePhp,
    /Safe_Coerce_coerce/,
    'Safe.Coerce module preserves reference to coerce',
  );

  runPhpWithStubs(
    php,
    `
$GLOBALS['Safe_Coerce_coerce'] = fn($_dict) => fn($x) => $x;
$samples = [
  42,
  -0.0,
  INF,
  -INF,
  'hello',
  true,
  false,
  (object)['k' => 'v', 'n' => 7],
  new \\Data\\Maybe\\Data_Maybe_Just('wrapped'),
];
foreach ($samples as $idx => $val) {
  if (($GLOBALS['Demo_leftUnsafe'])($val) !== $val) throw new \\Exception("leftUnsafe $idx");
  if (($GLOBALS['Demo_rightUnsafe'])($val) !== $val) throw new \\Exception("rightUnsafe $idx");
  if (\\Demo\\majDemo_satmajSafe__phpurs_exact($val) !== $val) throw new \\Exception("satSafe $idx");
  if (($GLOBALS['Demo_binSafe'])($val) !== $val) throw new \\Exception("binSafe $idx");
}
if (!is_nan(($GLOBALS['Demo_leftUnsafe'])(NAN))) throw new \\Exception('leftUnsafe NaN');
if (!is_nan(\\Demo\\majDemo_satmajSafe__phpurs_exact(NAN))) throw new \\Exception('satSafe NaN');
if (\\fdiv(1.0, \\Demo\\majDemo_satmajSafe__phpurs_exact(-0.0)) !== -INF) throw new \\Exception('satSafe -0.0');
if (($GLOBALS['Demo_impureSafe'])('ok') !== 'ok') {
  throw new \\Exception('impureSafe runtime');
}
`,
  );
});
