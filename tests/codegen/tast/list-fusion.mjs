// Regression tests for Phpurs.TastPass.ListFusion:
// - Arbitrary 2-ctor list ADT range -> revFilter -> foldl and range -> foldl
// - Progression sieve fusion sum(sieve(range lo hi))
// - ListFusion.ArrayRange ascending fusion + descending rangeImpl fallback
// - Soundness refusals (wrong step, non-2-ctor ADT) and idempotence.
import assert from 'node:assert/strict';
import test from 'node:test';
import * as ListFusion from '../../../output/Phpurs.TastPass.ListFusion/index.js';
import { size } from '../../../output/Data.Set/index.js';
import { execPhpWithRuntime } from '../fixtures/runtime.mjs';
import {
  S,
  T,
  Just,
  Tuple,
  int,
  bool,
  typed,
  q as qMod,
  v as vMod,
  loc as rawLoc,
  lit as rawLit,
  app as rawApp,
  uapp,
  abs as rawAbs,
  letRec as rawLetRec,
  branch as rawBranch,
  fail,
  add,
  subInt,
  mulInt,
  modInt,
  lt,
  eqInt,
  boolNot,
  makeModule,
  render,
  renderModule,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

const q = (n, m = 'SeqDemo') => qMod(n, m);
const v = (n, m = 'SeqDemo') => vMod(n, m);
const loc = (n, name = 'p' + n, ty = int) => typed(ty, rawLoc(n, name));
const lit = (n) => typed(int, rawLit(n));
const app = (f, args, ty = int) => typed(ty, rawApp(f, args));
const abs = (ns, body, ty = int) =>
  typed(
    ty,
    new S.Abs(
      ns.map((n) => new Tuple(new Just('p' + n), n)),
      body,
    ),
  );
const isSeqTag = (ctorName, subj) =>
  typed(bool, new S.PrimOp(new S.Op1(new S.OpIsTag(q(ctorName)), subj)));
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
const branch = (pairs, fb, ty = int) => typed(ty, rawBranch(pairs, fb));
const letRec = (lvl, name, fn, body, ty = int) => typed(ty, rawLetRec(lvl, [[name, fn]], body));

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
          [isSeqTag('Empty', loc(2, 'p2', seqTy)), loc(1, 'p1')],
          [
            isSeqTag('Push', loc(2, 'p2', seqTy)),
            app(v('reduce'), [
              loc(0, 'p0'),
              app(loc(0, 'p0'), [loc(1, 'p1'), field(loc(2, 'p2', seqTy), 0)]),
              field(loc(2, 'p2', seqTy), 1),
            ]),
          ],
        ],
        fail('fail'),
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
        [[typed(bool, lt(loc(lvl + 1), loExpr)), loc(lvl + 2, 'p' + (lvl + 2), seqTy)]],
        app(
          loc(lvl, 'rg'),
          [
            typed(int, subInt(loc(lvl + 1), lit(step))),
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
          [isSeqTag('Empty', loc(lvl + 1, 'xs', seqTy)), loc(lvl + 2, 'acc', seqTy)],
          [
            isSeqTag('Push', loc(lvl + 1, 'xs', seqTy)),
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
        fail('fail'),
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
            [
              isSeqTag('Empty', loc(lvl + 1, 'p' + (lvl + 1), seqTy)),
              loc(lvl + 2, 'p' + (lvl + 2), seqTy),
            ],
            [
              isSeqTag('Push', loc(lvl + 1, 'p' + (lvl + 1), seqTy)),
              app(
                loc(lvl, 'rv'),
                [
                  field(loc(lvl + 1, 'p' + (lvl + 1), seqTy), 1),
                  pushCtor(
                    field(loc(lvl + 1, 'p' + (lvl + 1), seqTy), 0),
                    loc(lvl + 2, 'p' + (lvl + 2), seqTy),
                  ),
                ],
                seqTy,
              ),
            ],
          ],
          fail('fail'),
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
            [
              isSeqTag('Empty', loc(lvl + 1, 'ys', seqTy)),
              rev(lvl + 10, loc(lvl + 2, 'fa', seqTy)),
            ],
            [
              isSeqTag('Push', loc(lvl + 1, 'ys', seqTy)),
              branch(
                [
                  [
                    typed(
                      bool,
                      boolNot(
                        typed(
                          bool,
                          eqInt(
                            typed(int, modInt(field(loc(lvl + 1, 'ys', seqTy), 0), loc(pLvl, 'p'))),
                            lit(0),
                          ),
                        ),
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
          fail('fail'),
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
          [isSeqTag('Empty', loc(0, 'p0', seqTy)), emptyCtor()],
          [
            isSeqTag('Push', loc(0, 'p0', seqTy)),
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
        fail('fail'),
        seqTy,
      ),
      new T.Func([seqTy], seqTy),
    ),
  );
};

const mkMod = (bindings, dataDecls = [seqDecl]) =>
  makeModule(bindings, { name: 'SeqDemo', dataDecls });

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
                (x) => typed(bool, eqInt(typed(int, modInt(x, lit(3))), lit(2))),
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
                typed(int, add(typed(int, mulInt(loc(30), lit(10))), loc(31))),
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

  const php = renderModule(mod);
  assert.match(php, /__phpurs_lf_0_0/);
  assert.match(php, /__si_f0_fst_0/, 'FilteredSeries closed form emitted for mod 3 === 2');
  assert.match(php, /__phpurs_sieve_0_0/);

  const out = execPhpWithRuntime(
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

test('ListFusion.ArrayRange: fuses ascending range+filter+fold and falls back on descending range', () => {
  const sumMod3 = new Tuple(
    'sumMod3',
    rawAbs(
      [0, 1],
      rawApp(vMod('foldlArray', 'Data.Foldable'), [
        vMod('intAdd', 'Data.Semiring'),
        rawLit(0),
        uapp(vMod('filterImpl', 'Data.Array'), [
          rawAbs([2], eqInt(modInt(rawLoc(2), rawLit(3)), rawLit(0))),
          uapp(vMod('rangeImpl', 'Data.Array'), [rawLoc(0), rawLoc(1)]),
        ]),
      ]),
    ),
  );
  const sumPlain = new Tuple(
    'sumPlain',
    rawAbs(
      [0, 1],
      rawApp(vMod('foldlArray', 'Data.Foldable'), [
        vMod('intAdd', 'Data.Semiring'),
        rawLit(10),
        uapp(vMod('rangeImpl', 'Data.Array'), [rawLoc(0), rawLoc(1)]),
      ]),
    ),
  );
  const php = render([
    { recursive: false, bindings: [sumMod3] },
    { recursive: false, bindings: [sumPlain] },
  ]);
  assert.match(php, /__phpurs_lf_/, 'expected guarded ListFusion worker');
  assert.match(php, /__si_/, 'expected ScalarInduction closed form on fused worker');

  const stubs = `
namespace Data\\Semiring { $GLOBALS['Data_Semiring_intAdd'] = fn($a, $b) => $a + $b; }
namespace Data\\Array { $GLOBALS['Data_Array_rangeImpl'] = fn($a, $b) => \\range($a, $b); }
namespace Data\\Foldable {
  function majData_majFoldable_foldlmajArray($f, $acc, $xs) {
    foreach ($xs as $x) { $acc = $f($acc, $x); }
    return $acc;
  }
}
`;
  runPhpWithStubs(
    php,
    `
    $GLOBALS['Data_Unit_unit'] = null;
    $got = [
      \\Demo\\majDemo_summajMod3__phpurs_exact(1, 20),
      \\Demo\\majDemo_summajMod3__phpurs_exact(10, 1),
      \\Demo\\majDemo_summajPlain__phpurs_exact(1, 10),
      \\Demo\\majDemo_summajPlain__phpurs_exact(5, 1),
    ];
    if ($got !== [63, 18, 65, 25]) { throw new \\Exception('mismatch: ' . json_encode($got)); }
    `,
    stubs,
  );
});

test('ListFusion.Sieve: fuses when LetRec filter wraps Cons.tail and range/sieve are Let-bound', () => {
  // Build a sieve whose Cons branch places `LetRec sf in sieve (sf xs Nil)`
  // inside Cons.tail (the shape produced by let-floating in PBO), and bind
  // intermediate range/sieve values via `Let` in the consumer.
  const rev = (lvl, accExpr) =>
    letRec(
      lvl,
      'rv',
      abs(
        [lvl + 1, lvl + 2],
        branch(
          [
            [
              isSeqTag('Empty', loc(lvl + 1, 'p' + (lvl + 1), seqTy)),
              loc(lvl + 2, 'p' + (lvl + 2), seqTy),
            ],
            [
              isSeqTag('Push', loc(lvl + 1, 'p' + (lvl + 1), seqTy)),
              app(
                loc(lvl, 'rv'),
                [
                  field(loc(lvl + 1, 'p' + (lvl + 1), seqTy), 1),
                  pushCtor(
                    field(loc(lvl + 1, 'p' + (lvl + 1), seqTy), 0),
                    loc(lvl + 2, 'p' + (lvl + 2), seqTy),
                  ),
                ],
                seqTy,
              ),
            ],
          ],
          fail('fail'),
          seqTy,
        ),
        new T.Func([seqTy, seqTy], seqTy),
      ),
      app(loc(lvl, 'rv'), [accExpr, emptyCtor()], seqTy),
      seqTy,
    );
  const floatedTail = letRec(
    2,
    'sf',
    abs(
      [3, 4],
      branch(
        [
          [isSeqTag('Empty', loc(3, 'p3', seqTy)), rev(12, loc(4, 'p4', seqTy))],
          [
            isSeqTag('Push', loc(3, 'p3', seqTy)),
            branch(
              [
                [
                  typed(
                    bool,
                    boolNot(
                      typed(
                        bool,
                        eqInt(
                          typed(int, modInt(field(loc(3, 'p3', seqTy), 0), loc(1, 'p'))),
                          lit(0),
                        ),
                      ),
                    ),
                  ),
                  app(
                    loc(2, 'sf'),
                    [
                      field(loc(3, 'p3', seqTy), 1),
                      pushCtor(field(loc(3, 'p3', seqTy), 0), loc(4, 'p4', seqTy)),
                    ],
                    seqTy,
                  ),
                ],
              ],
              app(loc(2, 'sf'), [field(loc(3, 'p3', seqTy), 1), loc(4, 'p4', seqTy)], seqTy),
              seqTy,
            ),
          ],
        ],
        fail('fail'),
        seqTy,
      ),
      new T.Func([seqTy, seqTy], seqTy),
    ),
    app(v('cull'), [app(loc(2, 'sf'), [field(loc(0, 'p0', seqTy), 1), emptyCtor()], seqTy)], seqTy),
    seqTy,
  );
  const floatedSieve = new Tuple(
    'cull',
    abs(
      [0],
      branch(
        [
          [isSeqTag('Empty', loc(0, 'p0', seqTy)), emptyCtor()],
          [
            isSeqTag('Push', loc(0, 'p0', seqTy)),
            new S.Let(
              new Just('p'),
              1,
              field(loc(0, 'p0', seqTy), 0),
              pushCtor(loc(1, 'p'), floatedTail),
            ),
          ],
        ],
        fail('fail'),
        seqTy,
      ),
      new T.Func([seqTy], seqTy),
    ),
  );

  const consumer = new Tuple(
    'sieve_let',
    abs(
      [0, 1],
      new S.Let(
        new Just('rng'),
        40,
        mkRangeLetRec(20, loc(0), loc(1)),
        new S.Let(
          new Just('sv'),
          41,
          app(v('cull'), [loc(40, 'rng', seqTy)], seqTy),
          app(v('reduce'), [v('intAdd', 'Data.Semiring'), lit(0), loc(41, 'sv', seqTy)]),
        ),
      ),
      new T.Func([int, int], int),
    ),
  );

  const mod = mkMod([
    { recursive: true, bindings: [mkFoldl()] },
    { recursive: true, bindings: [floatedSieve] },
    { recursive: false, bindings: [consumer] },
  ]);
  const res = ListFusion.optimize(mod);
  assert.equal(res.phpWorkers.length, 1, 'expected progression-sieve worker for floated tail');

  const php = renderModule(mod);
  assert.match(php, /__phpurs_sieve_0_0/, 'expected sieve worker emitted in PHP');
  const out = execPhpWithRuntime(
    php,
    `$GLOBALS['Data_Semiring_intAdd'] = fn($a, $b) => $a + $b;
    echo json_encode([
      $GLOBALS['SeqDemo_sieve_let'](2, 30),
      $GLOBALS['SeqDemo_sieve_let'](2, 500),
      $GLOBALS['SeqDemo_sieve_let'](5, 2),
    ]);`,
  );
  assert.equal(out, '[129,21536,0]');
});
