// Regression tests for EffectLoops codegen lowering: Effect.forE,
// monadRecEffect.tailRecM, Branch-of-Abs Effect-TCO repeatability,
// and direct Effect.Exception try/catchException lowering.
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
  lit,
  litStr,
  app,
  uapp,
  abs,
  let_,
  rec,
  prop,
  ctor,
  isTag,
  sumField,
  add,
  subInt,
  lt,
  gte,
  eqInt,
  render,
  runPhp,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('EffectLoops: direct Effect.forE and un-inlined monadRecEffect.tailRecM lower to native loops', () => {
  const sumForE = new Tuple(
    'sumForE',
    abs(
      [0],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('acc'),
          1,
          new S.PrimEffect(new S.EffectRefNew(lit(0))),
          new S.EffectBind(
            Nothing.value,
            2,
            uapp(v('forE', 'Effect'), [
              lit(0),
              loc(0),
              abs(
                [3],
                new S.EffectDefer(
                  new S.EffectBind(
                    new Just('cur'),
                    4,
                    new S.PrimEffect(new S.EffectRefRead(loc(1, 'acc'))),
                    new S.PrimEffect(
                      new S.EffectRefWrite(loc(1, 'acc'), add(loc(4, 'cur'), loc(3))),
                    ),
                  ),
                ),
              ),
            ]),
            new S.PrimEffect(new S.EffectRefRead(loc(1, 'acc'))),
          ),
        ),
      ),
    ),
  );

  const sumTailRecM = new Tuple(
    'sumTailRecM',
    abs(
      [0],
      app(prop(v('monadRecEffect', 'Control.Monad.Rec.Class'), 'tailRecM'), [
        abs(
          [1],
          new S.EffectDefer(
            new S.Branch(
              [
                new S.Pair(
                  lt(loc(1), loc(0)),
                  new S.EffectPure(ctor('Loop', 'Control.Monad.Rec.Class', [add(loc(1), lit(1))])),
                ),
              ],
              new S.EffectPure(ctor('Done', 'Control.Monad.Rec.Class', [loc(1)])),
            ),
          ),
        ),
        lit(0),
      ]),
    ),
  );

  const php = render([{ recursive: false, bindings: [sumForE, sumTailRecM] }]);
  assert.match(php, /while \(/, 'forE lowers to a native while loop');
  assert.match(php, /goto tco_eff_loop_/, 'tailRecM lowers to an allocation-free goto loop');
  assert.doesNotMatch(
    php,
    /Control_Monad_Rec_Class_monadRecEffect/,
    'monadRecEffect call eliminated',
  );
  runPhp(
    php,
    `
$r1 = (\\Demo\\majDemo_summajFormajE(10))();
if ($r1 !== 45) throw new \\Exception("sumForE: $r1");
$r2 = (\\Demo\\majDemo_summajTailmajRecmajM(1000))();
if ($r2 !== 1000) throw new \\Exception("sumTailRecM: $r2");
`,
  );
});

test('EffectLoops: Branch-of-Abs eta-lifting and Effect-TCO repeatability', () => {
  // loop i n = if i >= n then const (\s -> EffectPure s)
  //            else \r s -> EffectBind (EffectPure (s + r)) (\s2 -> loop (i + 1) n r s2)
  const effLoop = new Tuple(
    'effLoop',
    abs(
      [0, 1],
      new S.Branch(
        [
          new S.Pair(
            gte(loc(0), loc(1)),
            app(v('const', 'Data.Function'), [
              abs([2], new S.EffectDefer(new S.EffectPure(loc(2)))),
            ]),
          ),
        ],
        abs(
          [3, 4],
          new S.EffectDefer(
            new S.EffectBind(
              new Just('s2'),
              5,
              new S.EffectPure(add(loc(4), loc(3))),
              app(app(v('effLoop'), [add(loc(0), lit(1)), loc(1)]), [loc(3), loc(5, 's2')]),
            ),
          ),
        ),
      ),
    ),
  );

  const php = render([{ recursive: true, bindings: [effLoop] }]);
  assert.match(
    php,
    /tco_loop_Demo_effLoop:/,
    'Branch-of-Abs + Effect-TCO lowered to flat goto loop',
  );
  assert.doesNotMatch(php, /Data_Function_const/, '1-arg const lowered');

  runPhp(
    php,
    `
$thunk = \\Demo\\majDemo_effmajLoop(0, 50000, 3, 10);
$r1 = $thunk();
$r2 = $thunk();
if ($r1 !== 150010 || $r2 !== 150010) {
  throw new \\Exception("effLoop repeatability/TCO failed: r1=$r1 r2=$r2");
}
`,
  );
});

test('EffectLoops: Effect.Exception try and catchException lower to native try/catch', () => {
  // Effect.Exception.try lowers to native PHP try/catch.
  const tryDiv = new Tuple(
    'tryDiv',
    abs(
      [0],
      app(v('try', 'Effect.Exception'), [
        new S.EffectDefer(
          new S.Branch(
            [
              new S.Pair(
                eqInt(loc(0), lit(0)),
                app(v('throw', 'Effect.Exception'), [litStr('zero')]),
              ),
            ],
            new S.EffectPure(add(loc(0), lit(10))),
          ),
        ),
      ]),
    ),
  );
  // Effect.Exception.catchException inlines 1-arg handler directly.
  const catchDef = new Tuple(
    'catchDef',
    abs(
      [0],
      app(v('catchException', 'Effect.Exception'), [
        abs([1], new S.EffectPure(lit(-1))),
        new S.EffectDefer(
          new S.Branch(
            [
              new S.Pair(
                eqInt(loc(0), lit(0)),
                app(v('throw', 'Effect.Exception'), [litStr('boom')]),
              ),
            ],
            new S.EffectPure(loc(0)),
          ),
        ),
      ]),
    ),
  );

  const php = render([{ recursive: false, bindings: [tryDiv, catchDef] }]);

  assert.match(
    php,
    /try \{[\s\S]*catch \(\\Throwable/,
    'try & catchException emit native try/catch',
  );
  assert.doesNotMatch(
    php,
    /Effect_Exception_try|Effect_Exception_catchException/,
    'no FFI try wrappers',
  );

  const excStub = `
namespace Effect\\Exception {
  $GLOBALS['Data_Unit_unit'] = null;
  $GLOBALS['Effect_Exception_throw'] = static fn($msg) => static function() use ($msg) { throw new \\Exception($msg); };
}
`;
  runPhpWithStubs(
    php,
    `
$ok = (\\Demo\\majDemo_trymajDiv(5))();
$err = (\\Demo\\majDemo_trymajDiv(0))();
if (!($ok instanceof \\Data\\Either\\Data_Either_Right) || $ok->value0 !== 15) throw new \\Exception('tryDiv Right');
if (!($err instanceof \\Data\\Either\\Data_Either_Left)) throw new \\Exception('tryDiv Left');
if ((\\Demo\\majDemo_catchmajDef(7))() !== 7 || (\\Demo\\majDemo_catchmajDef(0))() !== -1) throw new \\Exception('catchDef');
`,
    excStub,
  );
});

test('EffectLoops: PBO-inlined tailRecM step bodies lower to allocation-free goto loops', () => {
  // PBO beta-reduces small non-recursive tailRecM step lambdas directly into
  // the initial EffectBind and the Loop arm of Effect.untilE / ST.while.
  const stepBody = (name, lvl, accRefLvl) =>
    new S.Branch(
      [
        new S.Pair(
          lt(loc(lvl, name), lit(1)),
          new S.EffectBind(
            new Just('res'),
            20,
            new S.PrimEffect(new S.EffectRefRead(loc(accRefLvl, 'acc'))),
            new S.EffectPure(ctor('Done', 'Control.Monad.Rec.Class', [loc(20, 'res')])),
          ),
        ),
      ],
      new S.EffectBind(
        new Just('prev'),
        21,
        new S.PrimEffect(new S.EffectRefRead(loc(accRefLvl, 'acc'))),
        new S.EffectBind(
          Nothing.value,
          22,
          new S.PrimEffect(
            new S.EffectRefWrite(loc(accRefLvl, 'acc'), add(loc(21, 'prev'), loc(lvl, name))),
          ),
          new S.EffectPure(
            ctor('Loop', 'Control.Monad.Rec.Class', [subInt(loc(lvl, name), lit(1))]),
          ),
        ),
      ),
    );

  const inlinedUntil = new Tuple(
    'inlinedUntil',
    abs(
      [0],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('acc'),
          1,
          new S.PrimEffect(new S.EffectRefNew(lit(0))),
          new S.EffectBind(
            new Just('v0'),
            2,
            new S.Let(new Just('i0'), 10, loc(0), stepBody('i0', 10, 1)),
            new S.EffectBind(
              new Just('r'),
              3,
              new S.PrimEffect(new S.EffectRefNew(loc(2, 'v0'))),
              new S.EffectBind(
                Nothing.value,
                4,
                app(v('untilE', 'Effect'), [
                  new S.EffectDefer(
                    new S.EffectBind(
                      new Just('cur'),
                      5,
                      new S.PrimEffect(new S.EffectRefRead(loc(3, 'r'))),
                      new S.Branch(
                        [
                          new S.Pair(
                            isTag('Loop', 'Control.Monad.Rec.Class', loc(5, 'cur')),
                            new S.EffectBind(
                              new Just('nxt'),
                              6,
                              new S.Let(
                                new Just('i1'),
                                11,
                                sumField(
                                  loc(5, 'cur'),
                                  'Loop',
                                  'Step',
                                  0,
                                  'Control.Monad.Rec.Class',
                                ),
                                stepBody('i1', 11, 1),
                              ),
                              new S.EffectBind(
                                Nothing.value,
                                7,
                                new S.PrimEffect(new S.EffectRefWrite(loc(3, 'r'), loc(6, 'nxt'))),
                                new S.EffectPure(new S.Lit(new T.LitBoolean(false))),
                              ),
                            ),
                          ),
                          new S.Pair(
                            isTag('Done', 'Control.Monad.Rec.Class', loc(5, 'cur')),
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
                  8,
                  new S.PrimEffect(new S.EffectRefRead(loc(3, 'r'))),
                  new S.EffectPure(
                    new S.Branch(
                      [
                        new S.Pair(
                          isTag('Done', 'Control.Monad.Rec.Class', loc(8, 'fin')),
                          sumField(loc(8, 'fin'), 'Done', 'Step', 0, 'Control.Monad.Rec.Class'),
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

  const php = render([{ recursive: false, bindings: [inlinedUntil] }]);
  const effStart = php.indexOf('function majDemo_inlinedmajUntil__phpurs_eff(');
  const sec = php.slice(effStart, php.indexOf('\n}\n', effStart) + 2);
  assert.match(sec, /tco_eff_loop_/, 'PBO-inlined tailRecM lowers to flat goto loop');
  assert.doesNotMatch(
    sec,
    /Control_Monad_Rec_Class_(Loop|Done)/,
    'zero Loop/Done allocations in PBO-inlined tailRecM loop',
  );
  assert.doesNotMatch(sec, /while \(/, 'no Ref/while fallback emitted');

  runPhpWithStubs(
    php,
    `
$GLOBALS['Data_Unit_unit'] = null;
if ((\\Demo\\majDemo_inlinedmajUntil(0))() !== 0) throw new \\Exception('inlinedUntil(0)');
if ((\\Demo\\majDemo_inlinedmajUntil(10))() !== 55) throw new \\Exception('inlinedUntil(10)');
`,
  );
});

test('EffectLoops.FoldM.translateTraverseEffect: lowers Effect traverseArrayImpl inline and dynamic', () => {
  const travInline = new Tuple(
    'travInline',
    abs(
      [0],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('r'),
          1,
          new S.EffectPure(new S.Lit(new T.LitRecord([new T.Prop('value', lit(0))]))),
          app(v('traverseArrayImpl', 'Data.Traversable'), [
            prop(v('applyEffect', 'Effect'), 'apply'),
            prop(v('functorEffect', 'Effect'), 'map'),
            prop(v('applicativeEffect', 'Effect'), 'pure'),
            abs([2], new S.EffectDefer(new S.EffectPure(add(loc(2), lit(10))))),
            loc(0),
          ]),
        ),
      ),
    ),
  );
  const travDyn = new Tuple(
    'travDyn',
    abs(
      [0, 1],
      new S.EffectDefer(
        app(v('traverseArrayImpl', 'Data.Traversable'), [
          prop(v('applyEffect', 'Effect'), 'apply'),
          prop(v('functorEffect', 'Effect'), 'map'),
          prop(v('applicativeEffect', 'Effect'), 'pure'),
          loc(0),
          loc(1),
        ]),
      ),
    ),
  );
  const php = render([
    { recursive: false, bindings: [travInline] },
    { recursive: false, bindings: [travDyn] },
  ]);
  assert.doesNotMatch(php, /traversemajArraymajImpl/, 'expected Effect traverseArrayImpl lowered');
  runPhpWithStubs(
    php,
    `
    $GLOBALS['Data_Unit_unit'] = null;
    $acc = 0;
    $step = function($x) use (&$acc) { return function() use (&$acc, $x) { $acc += $x; return $acc; }; };
    $r1 = \\phpurs_execute_effect(\\Demo\\majDemo_travmajInline__phpurs_exact([1, 2, 3]));
    $r2 = \\phpurs_execute_effect(\\Demo\\majDemo_travmajDyn__phpurs_exact($step, [5, 7, 11]));
    if ([$r1, $r2] !== [[11, 12, 13], [5, 12, 23]]) {
      throw new \\Exception('mismatch: ' . json_encode([$r1, $r2]));
    }
    `,
  );
});

test('EffectLoops.TailRecMatch: lowers Let-aliased EffectRefRead in inlined untilE loop', () => {
  // PBO CSE can hoist `let readR = EffectRefRead r` above `untilE` and reuse it
  // in both the loop body and the post-loop read.
  const stepBody = (sName, sLvl) =>
    new S.Branch(
      [
        new S.Pair(
          lt(prop(loc(sLvl, sName), 'i'), loc(0)),
          new S.EffectPure(
            ctor('Loop', 'Control.Monad.Rec.Class', [
              rec([
                ['i', add(prop(loc(sLvl, sName), 'i'), lit(1))],
                ['acc', add(prop(loc(sLvl, sName), 'acc'), prop(loc(sLvl, sName), 'i'))],
              ]),
            ]),
          ),
        ),
      ],
      new S.EffectPure(ctor('Done', 'Control.Monad.Rec.Class', [prop(loc(sLvl, sName), 'acc')])),
    );

  const loopWithReadAlias = new Tuple(
    'loopReadAlias',
    abs(
      [0],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('v0'),
          1,
          let_(
            10,
            rec([
              ['i', lit(0)],
              ['acc', lit(0)],
            ]),
            stepBody('s0', 10),
            's0',
          ),
          new S.EffectBind(
            new Just('r'),
            2,
            new S.PrimEffect(new S.EffectRefNew(loc(1, 'v0'))),
            let_(
              3,
              new S.PrimEffect(new S.EffectRefRead(loc(2, 'r'))),
              new S.EffectBind(
                Nothing.value,
                4,
                app(v('untilE', 'Effect'), [
                  new S.EffectDefer(
                    new S.EffectBind(
                      new Just('cur'),
                      5,
                      loc(3, 'readR'),
                      new S.Branch(
                        [
                          new S.Pair(
                            isTag('Loop', 'Control.Monad.Rec.Class', loc(5, 'cur')),
                            new S.EffectBind(
                              new Just('nxt'),
                              6,
                              let_(
                                11,
                                sumField(
                                  loc(5, 'cur'),
                                  'Loop',
                                  'Step',
                                  0,
                                  'Control.Monad.Rec.Class',
                                ),
                                stepBody('s1', 11),
                                's1',
                              ),
                              new S.EffectBind(
                                Nothing.value,
                                7,
                                new S.PrimEffect(new S.EffectRefWrite(loc(2, 'r'), loc(6, 'nxt'))),
                                new S.EffectPure(new S.Lit(new T.LitBoolean(false))),
                              ),
                            ),
                          ),
                          new S.Pair(
                            isTag('Done', 'Control.Monad.Rec.Class', loc(5, 'cur')),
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
                  8,
                  loc(3, 'readR'),
                  new S.EffectPure(
                    new S.Branch(
                      [
                        new S.Pair(
                          isTag('Done', 'Control.Monad.Rec.Class', loc(8, 'fin')),
                          sumField(loc(8, 'fin'), 'Done', 'Step', 0, 'Control.Monad.Rec.Class'),
                        ),
                      ],
                      new S.Fail('unreachable'),
                    ),
                  ),
                ),
              ),
              'readR',
            ),
          ),
        ),
      ),
    ),
  );
  const php = render([{ recursive: false, bindings: [loopWithReadAlias] }]);
  const sec = php.slice(php.indexOf('// Demo_loopReadAlias'));
  assert.match(
    sec,
    /goto tco_eff_loop_/,
    'expected Let-aliased EffectRefRead lowered to goto loop',
  );
  assert.doesNotMatch(sec, /phpurs_ref_new|untilmajE/, 'expected zero Ref/untilE fallback');

  runPhpWithStubs(
    php,
    `
$GLOBALS['Data_Unit_unit'] = null;
if ((\\Demo\\majDemo_loopmajReadmajAlias(0))() !== 0) throw new \\Exception('alias(0)');
if ((\\Demo\\majDemo_loopmajReadmajAlias(10))() !== 45) throw new \\Exception('alias(10)');
`,
  );
});
