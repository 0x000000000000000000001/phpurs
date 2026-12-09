// Regression tests for EffectLoops codegen lowering: Effect.forE,
// monadRecEffect.tailRecM, Branch-of-Abs Effect-TCO repeatability,
// and direct Effect.Exception try/catchException lowering.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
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
  prop,
  ctor,
  add,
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
