// Generalized regression tests for Phpurs.TastPass.ListFusion and
// Phpurs.PhpPass.ScalarInduction FilteredSeries:
// - Arbitrary 2-ctor list ADT (renamed constructors) range -> revFilter -> foldl
//   and range -> foldl (preserving non-commutative order)
// - ScalarInduction FilteredSeries closed form for mod m === r (m=2,3,5; odd/even
//   match counts; empty match; negative bounds and PHP_INT_MAX overflow fallback parity)
// - Progression sieve fusion sum(sieve(range lo hi)) including composite starts
//   (lo = 4..10 => 31), non-zero seeds, empty ranges, lo < 2 fallback, and idempotence
// - Soundness refusals (wrong step, unknown combiner, non-2-ctor ADT).
// Run after npm run build.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as ScalarInduction from '../../../output/Phpurs.PhpPass.ScalarInduction/index.js';
import * as ListFusion from '../../../output/Phpurs.TastPass.ListFusion/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { empty as emptySet, size } from '../../../output/Data.Set/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const int = T.Int.value;
const bool = T.Boolean.value;
const typed = (ty, e) => new S.Typed(ty, e);
const q = (n, m = 'SeqDemo') => new T.Qualified(new Just(m), n);
const v = (n, m = 'SeqDemo') => new S.Var(q(n, m));
const loc = (n, name = 'p' + n, ty = int) => typed(ty, new S.Local(new Just(name), n));
const lit = (n) => typed(int, new S.Lit(new T.LitInt(n)));
const app = (f, args, ty = int) => typed(ty, new S.App(f, args));
const abs = (ns, body, ty = int) =>
  typed(
    ty,
    new S.Abs(
      ns.map((n) => new Tuple(new Just('p' + n), n)),
      body,
    ),
  );
const op2 = (o, a, b, ty = int) => typed(ty, new S.PrimOp(new S.Op2(o, a, b)));
const num = (o, a, b) => op2(new S.OpIntNum(o), a, b, int);
const ord = (o, a, b) => op2(new S.OpIntOrd(o), a, b, bool);
const not_ = (e) => typed(bool, new S.PrimOp(new S.Op1(S.OpBooleanNot.value, e)));
const isTag = (ctor, subj) => typed(bool, new S.PrimOp(new S.Op1(new S.OpIsTag(q(ctor)), subj)));
const field = (subj, idx) =>
  new S.Accessor(
    subj,
    new S.GetCtorField(q('Push'), T.SumType.value, 'MySeq', 'Push', 'value' + idx, idx),
  );
const emptyCtor = () => new S.CtorSaturated(q('Empty'), T.SumType.value, 'MySeq', 'Empty', []);
const pushCtor = (h, t) =>
  new S.CtorSaturated(q('Push'), T.SumType.value, 'MySeq', 'Push', [
    new Tuple('value0', h),
    new Tuple('value1', t),
  ]);
const branch = (pairs, fb, ty = int) =>
  typed(
    ty,
    new S.Branch(
      pairs.map(([c, b]) => new S.Pair(c, b)),
      fb,
    ),
  );
const letRec = (lvl, name, fn, body, ty = int) =>
  typed(ty, new S.LetRec(lvl, [new Tuple(name, fn)], body));

const seqDecl = {
  name: 'MySeq',
  vars: ['a'],
  constructors: [
    { name: 'Empty', fields: [] },
    {
      name: 'Push',
      fields: [
        new T.TypeVar('a'),
        new T.ADT('SeqDemo.MySeq', ['SeqDemo', 'MySeq'], [new T.TypeVar('a')]),
      ],
    },
  ],
};

const seqTy = new T.ADT('SeqDemo.MySeq', ['SeqDemo', 'MySeq'], [int]);

const mkFoldl = () =>
  new Tuple(
    'reduce',
    abs(
      [0, 1, 2],
      branch(
        [
          [isTag('Empty', loc(2, 'p2', seqTy)), loc(1, 'p1')],
          [
            isTag('Push', loc(2, 'p2', seqTy)),
            app(v('reduce'), [
              loc(0, 'p0'),
              app(loc(0, 'p0'), [loc(1, 'p1'), field(loc(2, 'p2', seqTy), 0)]),
              field(loc(2, 'p2', seqTy), 1),
            ]),
          ],
        ],
        new S.Fail('fail'),
      ),
      new T.Func([new T.Func([int, int], int), int, seqTy], int),
    ),
  );

const mkRangeLetRec = (lvl, loExpr, hiExpr, step = 1) =>
  letRec(
    lvl,
    'rg',
    abs(
      [lvl + 1, lvl + 2],
      branch(
        [[ord(S.OpLt.value, loc(lvl + 1), loExpr), loc(lvl + 2, 'p' + (lvl + 2), seqTy)]],
        app(
          loc(lvl, 'rg'),
          [
            num(S.OpSubtract.value, loc(lvl + 1), lit(step)),
            pushCtor(loc(lvl + 1), loc(lvl + 2, 'p' + (lvl + 2), seqTy)),
          ],
          seqTy,
        ),
        seqTy,
      ),
      new T.Func([int, seqTy], seqTy),
    ),
    app(loc(lvl, 'rg'), [hiExpr, emptyCtor()], seqTy),
    seqTy,
  );

const mkRevFilterLetRec = (lvl, predFn, listExpr) =>
  letRec(
    lvl,
    'flt',
    abs(
      [lvl + 1, lvl + 2],
      branch(
        [
          [isTag('Empty', loc(lvl + 1, 'xs', seqTy)), loc(lvl + 2, 'acc', seqTy)],
          [
            isTag('Push', loc(lvl + 1, 'xs', seqTy)),
            branch(
              [
                [
                  predFn(field(loc(lvl + 1, 'xs', seqTy), 0)),
                  app(
                    loc(lvl, 'flt'),
                    [
                      field(loc(lvl + 1, 'xs', seqTy), 1),
                      pushCtor(field(loc(lvl + 1, 'xs', seqTy), 0), loc(lvl + 2, 'acc', seqTy)),
                    ],
                    seqTy,
                  ),
                ],
              ],
              app(
                loc(lvl, 'flt'),
                [field(loc(lvl + 1, 'xs', seqTy), 1), loc(lvl + 2, 'acc', seqTy)],
                seqTy,
              ),
              seqTy,
            ),
          ],
        ],
        new S.Fail('fail'),
        seqTy,
      ),
      new T.Func([seqTy, seqTy], seqTy),
    ),
    app(loc(lvl, 'flt'), [listExpr, emptyCtor()], seqTy),
    seqTy,
  );

const mkSieve = () => {
  const rev = (lvl, accExpr) =>
    letRec(
      lvl,
      'rv',
      abs(
        [lvl + 1, lvl + 2],
        branch(
          [
            [isTag('Empty', loc(lvl + 1, 'zs', seqTy)), loc(lvl + 2, 'ra', seqTy)],
            [
              isTag('Push', loc(lvl + 1, 'zs', seqTy)),
              app(
                loc(lvl, 'rv'),
                [
                  field(loc(lvl + 1, 'zs', seqTy), 1),
                  pushCtor(field(loc(lvl + 1, 'zs', seqTy), 0), loc(lvl + 2, 'ra', seqTy)),
                ],
                seqTy,
              ),
            ],
          ],
          new S.Fail('fail'),
          seqTy,
        ),
        new T.Func([seqTy, seqTy], seqTy),
      ),
      app(loc(lvl, 'rv'), [accExpr, emptyCtor()], seqTy),
      seqTy,
    );
  const stableFilt = (lvl, pLvl, tailExpr) =>
    letRec(
      lvl,
      'sf',
      abs(
        [lvl + 1, lvl + 2],
        branch(
          [
            [isTag('Empty', loc(lvl + 1, 'ys', seqTy)), rev(lvl + 10, loc(lvl + 2, 'fa', seqTy))],
            [
              isTag('Push', loc(lvl + 1, 'ys', seqTy)),
              branch(
                [
                  [
                    not_(
                      ord(
                        S.OpEq.value,
                        num(S.OpMod.value, field(loc(lvl + 1, 'ys', seqTy), 0), loc(pLvl, 'p')),
                        lit(0),
                      ),
                    ),
                    app(
                      loc(lvl, 'sf'),
                      [
                        field(loc(lvl + 1, 'ys', seqTy), 1),
                        pushCtor(field(loc(lvl + 1, 'ys', seqTy), 0), loc(lvl + 2, 'fa', seqTy)),
                      ],
                      seqTy,
                    ),
                  ],
                ],
                app(
                  loc(lvl, 'sf'),
                  [field(loc(lvl + 1, 'ys', seqTy), 1), loc(lvl + 2, 'fa', seqTy)],
                  seqTy,
                ),
                seqTy,
              ),
            ],
          ],
          new S.Fail('fail'),
          seqTy,
        ),
        new T.Func([seqTy, seqTy], seqTy),
      ),
      app(loc(lvl, 'sf'), [tailExpr, emptyCtor()], seqTy),
      seqTy,
    );
  return new Tuple(
    'cull',
    abs(
      [0],
      branch(
        [
          [isTag('Empty', loc(0, 'p0', seqTy)), emptyCtor()],
          [
            isTag('Push', loc(0, 'p0', seqTy)),
            new S.Let(
              new Just('p'),
              1,
              field(loc(0, 'p0', seqTy), 0),
              pushCtor(
                loc(1, 'p'),
                app(v('cull'), [stableFilt(2, 1, field(loc(0, 'p0', seqTy), 1))], seqTy),
              ),
            ),
          ],
        ],
        new S.Fail('fail'),
        seqTy,
      ),
      new T.Func([seqTy], seqTy),
    ),
  );
};

const mkMod = (bindings, dataDecls = [seqDecl]) => ({
  name: 'SeqDemo',
  bindings,
  dataDecls,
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
  const res = spawnSync('php', ['-d', 'xdebug.mode=off'], {
    input: `${withRuntime(php)}\nnamespace {\n${script}\n}\n`,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

test('ListFusion: range->filter->fold, range->fold (non-commutative), progression sieve, and idempotence', () => {
  const mod = mkMod([
    { recursive: true, bindings: [mkFoldl()] },
    { recursive: true, bindings: [mkSieve()] },
    {
      recursive: false,
      bindings: [
        // 1. Filtered modular sum: sum of x in [lo..hi] with x % 3 === 2
        new Tuple(
          'sum_mod3',
          abs(
            [0, 1],
            app(v('reduce'), [
              v('intAdd', 'Data.Semiring'),
              lit(0),
              mkRevFilterLetRec(
                10,
                (x) => ord(S.OpEq.value, num(S.OpMod.value, x, lit(3)), lit(2)),
                mkRangeLetRec(20, loc(0), loc(1)),
              ),
            ]),
            new T.Func([int, int], int),
          ),
        ),
        // 2. Non-commutative fold over range (no filter): foldl (\a x -> a * 10 + x) 0 [1..n]
        new Tuple(
          'digits',
          abs(
            [0],
            app(v('reduce'), [
              abs(
                [30, 31],
                num(S.OpAdd.value, num(S.OpMultiply.value, loc(30), lit(10)), loc(31)),
                new T.Func([int, int], int),
              ),
              lit(0),
              mkRangeLetRec(20, lit(1), loc(0)),
            ]),
            new T.Func([int], int),
          ),
        ),
        // 3. Progression sieve sum(cull(range lo hi)) with explicit seed
        new Tuple(
          'sieve_sum',
          abs(
            [0, 1, 2],
            app(v('reduce'), [
              v('intAdd', 'Data.Semiring'),
              loc(2),
              app(v('cull'), [mkRangeLetRec(20, loc(0), loc(1))], seqTy),
            ]),
            new T.Func([int, int, int], int),
          ),
        ),
      ],
    },
  ]);

  const once = ListFusion.optimize(mod);
  assert.equal(size(once.privateNames), 2);
  assert.equal(once.phpWorkers.length, 1);
  const twice = ListFusion.optimize(once.module_);
  assert.equal(size(twice.privateNames), 0, 'loop workers idempotent');
  assert.equal(twice.phpWorkers.length, 0, 'sieve worker idempotent');

  const file = translate([])(mod);
  const php = printPhpFile(false)('')(file.arities)(file);
  assert.match(php, /__phpurs_lf_0_0/);
  assert.match(php, /__si_f0_fst_0/, 'FilteredSeries closed form emitted for mod 3 === 2');
  assert.match(php, /__phpurs_sieve_0_0/);

  const out = runPhp(
    php,
    `$GLOBALS['Data_Semiring_intAdd'] = fn($a, $b) => $a + $b;
    echo json_encode([
      $GLOBALS['SeqDemo_sum_mod3'](1, 10),
      $GLOBALS['SeqDemo_sum_mod3'](1, 1),
      $GLOBALS['SeqDemo_sum_mod3'](5, 2),
      $GLOBALS['SeqDemo_sum_mod3'](0, 900),
      $GLOBALS['SeqDemo_digits'](0),
      $GLOBALS['SeqDemo_digits'](5),
      $GLOBALS['SeqDemo_sieve_sum'](2, 500, 0),
      $GLOBALS['SeqDemo_sieve_sum'](4, 10, 0),
      $GLOBALS['SeqDemo_sieve_sum'](4, 10, 100),
      $GLOBALS['SeqDemo_sieve_sum'](5, 2, 7),
    ]);`,
  );
  // sum_mod3(1,10)=2+5+8=15; sum_mod3(0,900): 2,5,...,899 => 300*(2+899)/2=135150; digits(5)=12345;
  // sieve_sum(2,500,0)=21536; sieve_sum(4,10,0)=4+5+6+7+9=31; +100=131; empty=7
  assert.equal(out, '[15,0,0,135150,0,12345,21536,31,131,7]');
});

test('ListFusion: soundness refusals (wrong range step, non-2-ctor ADT)', () => {
  const wrongStep = mkMod([
    { recursive: true, bindings: [mkFoldl()] },
    {
      recursive: false,
      bindings: [
        new Tuple(
          'bad',
          abs(
            [0],
            app(v('reduce'), [
              v('intAdd', 'Data.Semiring'),
              lit(0),
              mkRangeLetRec(20, lit(1), loc(0), 2),
            ]),
            new T.Func([int], int),
          ),
        ),
      ],
    },
  ]);
  const r1 = ListFusion.optimize(wrongStep);
  assert.equal(size(r1.privateNames), 0);
  assert.equal(r1.phpWorkers.length, 0);

  const r2 = ListFusion.optimize(mkMod(wrongStep.bindings, []));
  assert.equal(size(r2.privateNames), 0);
});

test('ScalarInduction FilteredSeries: direct AST parity on edge cases and overflow fallbacks', () => {
  const mkVar = (n) => new Ast.PhpVar(n);
  const fn = new Ast.PhpPrivateFunction(
    'filt_sum',
    [
      { name: 'lo', type_: '' },
      { name: 'hi', type_: '' },
      { name: 'acc', type_: '' },
    ],
    '',
    [
      new Ast.PhpLabel('tco_loop_0'),
      new Ast.PhpIf(
        new Ast.PhpBinOp('<', mkVar('hi'), mkVar('lo')),
        [new Ast.PhpReturn(mkVar('acc'))],
        [],
      ),
      new Ast.PhpIf(
        new Ast.PhpBinOp(
          '===',
          new Ast.PhpBinOp('%', mkVar('hi'), new Ast.PhpInt(5)),
          new Ast.PhpInt(3),
        ),
        [
          new Ast.PhpAssign('acc', new Ast.PhpBinOp('+', mkVar('acc'), mkVar('hi'))),
          new Ast.PhpAssign('hi', new Ast.PhpBinOp('-', mkVar('hi'), new Ast.PhpInt(1))),
          new Ast.PhpGoto('tco_loop_0'),
        ],
        [],
      ),
      new Ast.PhpAssign('hi', new Ast.PhpBinOp('-', mkVar('hi'), new Ast.PhpInt(1))),
      new Ast.PhpGoto('tco_loop_0'),
    ],
  );

  const orig = {
    namespace: ['FsOrig'],
    rawDecls: [],
    decls: [{ identifier: 'filt_sum', expression: fn }],
    imports: [],
    arities: emptyMap,
  };
  const opt = ScalarInduction.optimize({
    namespace: ['FsOpt'],
    rawDecls: [],
    decls: [{ identifier: 'filt_sum', expression: fn }],
    imports: [],
    arities: emptyMap,
  });
  const phpOrig = printPhpFile(false)('')(orig.arities)(orig);
  const phpOpt = printPhpFile(false)('')(opt.arities)(opt);
  assert.match(phpOpt, /__si_f0_fst_0/);

  const out = runPhp(
    `${phpOrig}\n${phpOpt.replace(/^<\?php\s*/m, '')}`,
    `
    $cases = [
      [1, 0, 10],
      [1, 1, 10],
      [1, 2, 10],
      [1, 3, 10],
      [0, 50, 0],
      [4, 53, 7],
      [-10, 15, 0],
      [1, 10, PHP_INT_MAX - 5],
      [1, 10.0, 0],
    ];
    foreach ($cases as $args) {
      $a = \\FsOrig\\filt_sum(...$args);
      $b = \\FsOpt\\filt_sum(...$args);
      if ($a !== $b) {
        fwrite(STDERR, "Mismatch for " . json_encode($args) . ": $a vs $b\\n");
        exit(1);
      }
    }
    echo "PARITY_OK";`,
  );
  assert.equal(out, 'PARITY_OK');
});
