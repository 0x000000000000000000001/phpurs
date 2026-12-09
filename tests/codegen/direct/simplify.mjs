// Regression tests for the Simplify TAST pass: Branch-App commutation,
// Ord deforestation, record/constructor scalarization, composeImpl, empty-string
// checks, Data.Lazy fusion guards, saturated LetRec uncurrying, and case-of-case.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  T,
  Just,
  Tuple,
  v,
  loc,
  lit,
  litStr,
  app,
  uapp,
  abs,
  rec,
  prop,
  ctor,
  productField,
  sumField,
  add,
  subInt,
  mulInt,
  lt,
  eqInt,
  isTag,
  render,
  runPhp,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('Simplify: Branch-App commutation, Ord deforestation, record scalar replacement, and composeImpl', () => {
  const branchApp = new Tuple(
    'branchApp',
    abs(
      [0],
      app(
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(0)), abs([1], add(loc(1), lit(10))))],
          abs([1], add(loc(1), lit(20))),
        ),
        [loc(0)],
      ),
    ),
  );
  const ordDeforest = new Tuple(
    'ordDeforest',
    abs(
      [0, 1],
      isTag('LT', 'Data.Ordering', app(prop(v('ordInt', 'Data.Ord'), 'compare'), [loc(0), loc(1)])),
    ),
  );
  const recordElim = new Tuple(
    'recordElim',
    abs(
      [0],
      new S.Let(
        new Just('r'),
        1,
        rec([
          ['a', add(loc(0), lit(1))],
          ['b', add(loc(0), lit(2))],
        ]),
        add(prop(loc(1, 'r'), 'a'), prop(loc(1, 'r'), 'b')),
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

  const php = render([
    { recursive: false, bindings: [branchApp, ordDeforest, recordElim, composeBeta] },
  ]);
  assert.doesNotMatch(php, /Data_Ord_ordInt/, 'ordInt.compare + isTag LT deforested to <');
  assert.doesNotMatch(php, /composeImpl/, 'saturated composeImpl reduced and beta-inlined');
  assert.doesNotMatch(php, /\(object\)\["a" =>/, 'non-escaping record Let scalar-replaced');
  assert.match(php, /\(\$x0_0 < \$x1_1\)/, 'native < emitted');

  runPhp(
    php,
    `
if (\\Demo\\majDemo_branchmajApp(-3) !== 7 || \\Demo\\majDemo_branchmajApp(4) !== 24) throw new \\Exception('branchApp');
if (\\Demo\\majDemo_ordmajDeforest(1, 2) !== true || \\Demo\\majDemo_ordmajDeforest(2, 2) !== false) throw new \\Exception('ordDeforest');
if (\\Demo\\majDemo_recordmajElim(10) !== 23) throw new \\Exception('recordElim');
if (\\Demo\\majDemo_composemajBeta(3) !== 15) throw new \\Exception('composeBeta');
`,
  );
});

test('Simplify: CtorSaturated Let scalarization, empty-string length, force/defer, and Lazy fusion guards', () => {
  const defer = (body) => app(v('defer', 'Data.Lazy'), [abs([99], body)]);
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
      new S.Let(
        new Just('t'),
        1,
        ctor('Tuple', 'Data.Tuple', [add(loc(0), lit(1)), add(loc(0), lit(2))]),
        add(
          productField(loc(1, 't'), 'Tuple', 0, 'Data.Tuple'),
          productField(loc(1, 't'), 'Tuple', 1, 'Data.Tuple'),
        ),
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
      new S.Let(
        new Just('l1'),
        1,
        defer(add(loc(0), lit(1))),
        new S.Let(
          new Just('l2'),
          2,
          defer(mulInt(force(loc(1, 'l1')), lit(3))),
          defer(add(force(loc(2, 'l2')), lit(5))),
        ),
      ),
    ),
  );
  // Multi-force must NOT fuse (must preserve single evaluation).
  const lazyMulti = new Tuple(
    'lazyMulti',
    abs(
      [0],
      new S.Let(
        new Just('l1'),
        1,
        defer(app(loc(0), [lit(1)])),
        add(force(loc(1, 'l1')), force(loc(1, 'l1'))),
      ),
    ),
  );
  // Force inside an ordinary lambda must NOT fuse (must memoize across calls).
  const lazyInLam = new Tuple(
    'lazyInLam',
    abs(
      [0],
      new S.Let(
        new Just('l1'),
        1,
        defer(app(loc(0), [lit(1)])),
        abs([2], add(force(loc(1, 'l1')), loc(2))),
      ),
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

  // Known arity-3 module-local function.
  const helper3 = new Tuple('helper3', abs([0, 1, 2], add(add(loc(0), loc(1)), loc(2))));

  // Local LetRec with intermediate `let` frames between outer `\a` and inner `\b c`
  // where every call supplies 3 args and uses partial app `helper3 10`.
  const uncurryRec = new Tuple(
    'uncurryRec',
    abs(
      [0],
      new S.LetRec(
        1,
        [
          new Tuple(
            'loop',
            abs(
              [2],
              new S.Let(
                new Just('h'),
                3,
                app(v('helper3'), [lit(10)]),
                new S.Let(
                  new Just('step'),
                  4,
                  abs([5, 6], app(loc(3, 'h'), [loc(5), loc(6)])),
                  abs(
                    [7, 8],
                    new S.Branch(
                      [new S.Pair(lt(loc(2), lit(1)), app(loc(4, 'step'), [loc(7), loc(8)]))],
                      app(loc(1, 'loop'), [subInt(loc(2), lit(1)), add(loc(7), loc(2)), loc(8)]),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
        abs([9, 10], app(loc(1, 'loop'), [loc(0), loc(9), loc(10)])),
      ),
    ),
  );

  // Bounded zero-duplication case-of-case with identity rewrap.
  const caseOfCase = new Tuple(
    'caseOfCase',
    abs(
      [0],
      new S.Let(
        new Just('e1'),
        1,
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(0)), ctor('Left', 'Data.Either', [loc(0)]))],
          ctor('Right', 'Data.Either', [add(loc(0), lit(1))]),
        ),
        new S.Branch(
          [
            new S.Pair(
              isTag('Left', 'Data.Either', loc(1, 'e1')),
              ctor('Left', 'Data.Either', [fldEither(loc(1, 'e1'), 'Left', 0)]),
            ),
            new S.Pair(
              isTag('Right', 'Data.Either', loc(1, 'e1')),
              ctor('Right', 'Data.Either', [mulInt(fldEither(loc(1, 'e1'), 'Right', 0), lit(2))]),
            ),
          ],
          new S.Fail('unreachable'),
        ),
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

test('Simplify: join-point lambda inlining, shadowing guard, and use-count budget', () => {
  // 2-use join lambda: should inline both calls and allocate no local closure.
  const joinInline = new Tuple(
    'joinInline',
    abs(
      [0, 1],
      new S.Let(
        new Just('join'),
        2,
        abs([3, 4], add(mulInt(loc(3), loc(1)), loc(4))),
        new S.Branch(
          [
            new S.Pair(lt(loc(0), lit(0)), app(loc(2, 'join'), [subInt(lit(0), loc(0)), lit(1)])),
            new S.Pair(eqInt(loc(0), lit(0)), lit(99)),
          ],
          app(loc(2, 'join'), [loc(0), lit(2)]),
        ),
      ),
    ),
  );

  // 2-use UncurriedAbs/UncurriedApp join lambda (as emitted by PBO pattern-match sharing).
  const joinUncurried = new Tuple(
    'joinUncurried',
    abs(
      [0, 1],
      new S.Let(
        new Just('ujoin'),
        2,
        new S.UncurriedAbs(
          [new Tuple(new Just('a'), 3), new Tuple(new Just('b'), 4)],
          add(mulInt(loc(3, 'a'), loc(1)), loc(4, 'b')),
        ),
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(0)), uapp(loc(2, 'ujoin'), [subInt(lit(0), loc(0)), lit(3)]))],
          uapp(loc(2, 'ujoin'), [loc(0), lit(4)]),
        ),
      ),
    ),
  );

  // 4-use join lambda: exceeds joinPointMaxUses (3), must remain a local closure.
  const joinMany = new Tuple(
    'joinMany',
    abs(
      [0, 1],
      new S.Let(
        new Just('join'),
        2,
        abs([3, 4], add(mulInt(loc(3), loc(1)), loc(4))),
        new S.Branch(
          [
            new S.Pair(eqInt(loc(0), lit(0)), app(loc(2, 'join'), [lit(1), lit(1)])),
            new S.Pair(eqInt(loc(0), lit(1)), app(loc(2, 'join'), [lit(2), lit(2)])),
            new S.Pair(eqInt(loc(0), lit(2)), app(loc(2, 'join'), [lit(3), lit(3)])),
          ],
          app(loc(2, 'join'), [loc(0), lit(4)]),
        ),
      ),
    ),
  );

  // Shadowing guard: live inner binding shadows free var level 1 of join, must NOT inline.
  const joinShadow = new Tuple(
    'joinShadow',
    abs(
      [0, 1],
      new S.Let(
        new Just('join'),
        2,
        abs([3], add(loc(3), loc(1))),
        new S.Branch(
          [
            new S.Pair(
              lt(loc(0), lit(0)),
              new S.Let(new Just('sh'), 1, lit(100), app(loc(2, 'join'), [loc(1, 'sh')])),
            ),
          ],
          app(loc(2, 'join'), [loc(0)]),
        ),
      ),
    ),
  );

  // Deferred-loop guard: a 2-use lambda invoked inside a nested EffectDefer (as in
  // PBO-inlined tailRecM) must NOT be inlined so EffectLoops.TailRec can lower it.
  const joinDeferredLoop = new Tuple(
    'joinDeferredLoop',
    abs(
      [0],
      new S.EffectDefer(
        new S.Let(
          new Just('step'),
          1,
          abs(
            [2],
            new S.EffectDefer(
              new S.Branch(
                [
                  new S.Pair(
                    lt(loc(2), lit(1)),
                    new S.EffectPure(ctor('Done', 'Control.Monad.Rec.Class', [loc(2)])),
                  ),
                ],
                new S.EffectPure(ctor('Loop', 'Control.Monad.Rec.Class', [subInt(loc(2), lit(1))])),
              ),
            ),
          ),
          new S.EffectBind(
            new Just('v0'),
            3,
            app(loc(1, 'step'), [loc(0)]),
            new S.EffectBind(
              new Just('r'),
              4,
              new S.PrimEffect(new S.EffectRefNew(loc(3, 'v0'))),
              new S.EffectBind(
                new Just('u'),
                5,
                app(v('untilE', 'Effect'), [
                  new S.EffectDefer(
                    new S.EffectBind(
                      new Just('cur'),
                      6,
                      new S.PrimEffect(new S.EffectRefRead(loc(4, 'r'))),
                      new S.Branch(
                        [
                          new S.Pair(
                            isTag('Loop', 'Control.Monad.Rec.Class', loc(6, 'cur')),
                            new S.EffectBind(
                              new Just('nxt'),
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
                              new S.EffectBind(
                                new Just('w'),
                                8,
                                new S.PrimEffect(new S.EffectRefWrite(loc(4, 'r'), loc(7, 'nxt'))),
                                new S.EffectPure(new S.Lit(new T.LitBoolean(false))),
                              ),
                            ),
                          ),
                          new S.Pair(
                            isTag('Done', 'Control.Monad.Rec.Class', loc(6, 'cur')),
                            new S.EffectPure(new S.Lit(new T.LitBoolean(true))),
                          ),
                        ],
                        new S.Fail('unreachable'),
                      ),
                    ),
                  ),
                ]),
                new S.EffectBind(
                  new Just('fin'),
                  9,
                  new S.PrimEffect(new S.EffectRefRead(loc(4, 'r'))),
                  new S.EffectPure(
                    new S.Branch(
                      [
                        new S.Pair(
                          isTag('Done', 'Control.Monad.Rec.Class', loc(9, 'fin')),
                          sumField(loc(9, 'fin'), 'Done', 'Step', 0, 'Control.Monad.Rec.Class'),
                        ),
                      ],
                      new S.Fail('unreachable'),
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

  const php = render([
    {
      recursive: false,
      bindings: [joinInline, joinUncurried, joinMany, joinShadow, joinDeferredLoop],
    },
  ]);
  const inlineSec = php.slice(
    php.indexOf('function majDemo_joinmajInline__phpurs_exact'),
    php.indexOf('function majDemo_joinmajInline('),
  );
  const uncurriedSec = php.slice(
    php.indexOf('function majDemo_joinmajUncurried__phpurs_exact'),
    php.indexOf('function majDemo_joinmajUncurried('),
  );
  const manySec = php.slice(
    php.indexOf('function majDemo_joinmajMany__phpurs_exact'),
    php.indexOf('function majDemo_joinmajMany('),
  );
  const shadowSec = php.slice(
    php.indexOf('function majDemo_joinmajShadow__phpurs_exact'),
    php.indexOf('function majDemo_joinmajShadow('),
  );
  const deferredSec = php.slice(
    php.indexOf('function majDemo_joinmajDeferredmajLoop__phpurs_exact'),
    php.indexOf('function majDemo_joinmajDeferredmajLoop('),
  );

  assert.doesNotMatch(inlineSec, /function\(/, '2-use join lambda inlined without closure');
  assert.doesNotMatch(
    uncurriedSec,
    /function\(/,
    '2-use UncurriedAbs join lambda inlined without closure',
  );
  assert.match(manySec, /function\(/, '4-use join lambda exceeds budget and stays a closure');
  assert.match(shadowSec, /function\(/, 'shadowed free var prevents unsound join inlining');
  assert.match(
    deferredSec,
    /tco_eff_loop_/,
    '2-use tailRecM step lambda inside EffectDefer is preserved for TailRec lowering',
  );
  assert.doesNotMatch(
    deferredSec,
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
