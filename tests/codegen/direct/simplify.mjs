// Regression tests for the Simplify TAST pass: Branch-App commutation,
// Ord deforestation, record/constructor scalarization, composeImpl, empty-string
// checks, Data.Lazy fusion guards, saturated LetRec uncurrying, and case-of-case.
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
  app,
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
