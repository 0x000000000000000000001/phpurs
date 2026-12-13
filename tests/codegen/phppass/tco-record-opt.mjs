// Regression tests for the TcoRecordOpt PHP pass: unique-ownership single-clone
// and cross-field swap staging inside TCO loops while preserving caller immutability.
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
  litNum,
  litStr,
  litBool,
  app,
  abs,
  let_,
  letRec,
  rec,
  prop,
  ctor,
  tupleCtor,
  tupleField,
  add,
  subInt,
  eqInt,
  lte,
  gte,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('TcoRecordOpt: swap staging preserves caller record immutability', () => {
  // TCO loop swapping record fields via record update (tests unique-ownership
  // single-clone + RHS staging).
  const swapLoop = new Tuple(
    'swapLoop',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lte(loc(0), lit(0)), add(prop(loc(1), 'a'), prop(loc(1), 'b')))],
        app(v('swapLoop'), [
          subInt(loc(0), lit(1)),
          new S.Update(loc(1), [
            new T.Prop('a', prop(loc(1), 'b')),
            new T.Prop('b', add(prop(loc(1), 'a'), lit(1))),
          ]),
        ]),
      ),
    ),
  );

  const php = render([{ recursive: true, bindings: [swapLoop] }]);

  runPhpWithStubs(
    php,
    `
$orig = (object)['a' => 10, 'b' => 20];
$res = \\Demo\\majDemo_swapmajLoop(5, $orig);
// Step0:(10,20) -> 1:(20,11) -> 2:(11,21) -> 3:(21,12) -> 4:(12,22) -> 5:(22,13) => 35
if ($res !== 35) throw new \\Exception('swapLoop result: ' . $res);
if ($orig->a !== 10 || $orig->b !== 20) throw new \\Exception('swapLoop mutated caller object');
`,
  );
});

test('TcoRecordOpt.EffectLoop: scalarizes non-escaping tailRecM record state with swap staging', () => {
  const monadRecEff = v('monadRecEffect', 'Control.Monad.Rec.Class');
  const tailRecM = v('tailRecM', 'Control.Monad.Rec.Class');
  const stepFn = abs(
    [1],
    new S.EffectDefer(
      new S.Branch(
        [
          new S.Pair(
            lte(prop(loc(1), 'n'), lit(0)),
            new S.EffectPure(
              ctor('Done', 'Control.Monad.Rec.Class', [add(prop(loc(1), 'a'), prop(loc(1), 'b'))]),
            ),
          ),
        ],
        new S.EffectPure(
          ctor('Loop', 'Control.Monad.Rec.Class', [
            rec([
              ['n', subInt(prop(loc(1), 'n'), lit(1))],
              ['a', prop(loc(1), 'b')],
              ['b', add(prop(loc(1), 'a'), lit(1))],
            ]),
          ]),
        ),
      ),
    ),
  );
  const effSwapLoop = new Tuple(
    'effSwapLoop',
    abs(
      [0],
      new S.EffectDefer(
        app(tailRecM, [
          monadRecEff,
          stepFn,
          rec([
            ['n', loc(0)],
            ['a', lit(10)],
            ['b', lit(20)],
          ]),
        ]),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [effSwapLoop] }]);
  const effSec = php.slice(php.indexOf('// Demo_effSwapLoop'));
  assert.match(effSec, /tco_eff_loop_/, 'tailRecM lowered to tco_eff_loop_');
  assert.match(effSec, /\$__el_/, 'TcoRecordOpt.EffectLoop scalarized flat record state');
  assert.doesNotMatch(
    effSec.slice(effSec.indexOf('tco_eff_loop_')),
    /\(object\)\[/,
    'zero object allocations inside scalarized tco_eff_loop_',
  );

  runPhpWithStubs(
    php,
    `
$fn = \\Demo\\majDemo_effmajSwapmajLoop(5);
if ($fn() !== 35) throw new \\Exception('effSwapLoop result: ' . $fn());
`,
  );
});

test('TcoRecordOpt.CloneScalarize: rollback + chained clone updates preserve row-poly fields and caller immutability', () => {
  // Multi-type TCO loop with:
  // - chained updates (`s1 = s { a = ... }`, `s2 = s1 { b = ... }`)
  // - rollback branch (`s3 = s { tag = "err", ok = false }` discarding `s1`)
  // - Number (-0.0 / NaN), String, Boolean, Int fields, plus an untouched extra field
  // - exit returning `Tuple s.a s` (materializes `clone $s` preserving extra fields)
  const cloneLoop = new Tuple(
    'cloneLoop',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lte(loc(0), lit(0)), tupleCtor(prop(loc(1), 'a'), loc(1)))],
        let_(
          2,
          new S.Update(loc(1), [
            new T.Prop('a', add(prop(loc(1), 'a'), lit(10))),
            new T.Prop('ok', litBool(true)),
          ]),
          new S.Branch(
            [
              new S.Pair(
                eqInt(loc(0), lit(2)),
                // Rollback to pre-update `loc(1)`, discarding `loc(2)`
                app(v('cloneLoop'), [
                  subInt(loc(0), lit(1)),
                  new S.Update(loc(1), [
                    new T.Prop('tag', litStr('rolled')),
                    new T.Prop('ok', litBool(false)),
                  ]),
                ]),
              ),
              new S.Pair(
                eqInt(loc(0), lit(3)),
                // Chained update on `loc(2)`
                app(v('cloneLoop'), [
                  subInt(loc(0), lit(1)),
                  new S.Update(loc(2), [
                    new T.Prop('a', add(prop(loc(2), 'a'), lit(1))),
                    new T.Prop('tag', litStr('chained')),
                  ]),
                ]),
              ),
            ],
            app(v('cloneLoop'), [subInt(loc(0), lit(1)), loc(2)]),
          ),
        ),
      ),
    ),
  );

  // Escaping fallback: passing `loc(1)` into an external function inside the loop must NOT scalarize
  const escapeLoop = new Tuple(
    'escapeLoop',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lte(loc(0), lit(0)), loc(1))],
        let_(
          2,
          app(v('id', 'Demo'), [loc(1)]),
          app(v('escapeLoop'), [
            subInt(loc(0), lit(1)),
            new S.Update(loc(2), [new T.Prop('a', add(prop(loc(2), 'a'), lit(1)))]),
          ]),
        ),
      ),
    ),
  );
  const idFn = new Tuple('id', abs([0], loc(0)));

  const php = render([
    { recursive: true, bindings: [cloneLoop] },
    { recursive: false, bindings: [idFn] },
    { recursive: true, bindings: [escapeLoop] },
  ]);

  const cloneSec = php.slice(
    php.indexOf('// Demo_cloneLoop'),
    php.indexOf('function majDemo_clonemajLoop('),
  );
  assert.match(cloneSec, /\$__cs_/, 'CloneScalarize activated on rollback + chained updates');
  const loopBody = cloneSec.slice(cloneSec.indexOf('tco_loop_'));
  assert.equal(
    (loopBody.match(/clone /g) || []).length,
    1,
    'only 1 exit materialization clone in loop',
  );

  runPhpWithStubs(
    php,
    `
$orig = (object)['a' => 1, 'tag' => 'init', 'ok' => true, 'z' => -0.0, 'extra' => 'kept'];
$res = \\Demo\\majDemo_clonemajLoop__phpurs_exact(3, $orig);
// n=3 (chained): a=12, tag='chained', ok=true
// n=2 (rollback from a=12): a=12, tag='rolled', ok=false
// n=1 (default): a=22, tag='rolled', ok=true
if ($res->value0 !== 22 || $res->value1->a !== 22 || $res->value1->tag !== 'rolled' || $res->value1->ok !== true) {
  throw new \\Exception('cloneLoop mismatch: ' . json_encode($res));
}
if ($res->value1->extra !== 'kept' || fdiv(1.0, $res->value1->z) !== -INF) {
  throw new \\Exception('row-poly extra fields not preserved');
}
if ($orig->a !== 1 || $orig->tag !== 'init' || $orig->ok !== true) {
  throw new \\Exception('cloneLoop mutated caller object');
}
$escOrig = (object)['a' => 5];
$escRes = \\Demo\\majDemo_escapemajLoop__phpurs_exact(3, $escOrig);
if ($escRes->a !== 8 || $escOrig->a !== 5) throw new \\Exception('escapeLoop mismatch');
`,
  );
});

test('TcoRecordOpt.Scalarize: nested RecCtor + prefix aliases inside inline LetRec loop across mixed types', () => {
  // Inline LetRec loop accumulating Tuple (Tuple Int Number) { tag :: String, ok :: Boolean }
  // destructured via intermediate prefix locals and with an unchanged branch.
  const nestedInline = new Tuple(
    'nestedInline',
    abs(
      [0, 10],
      let_(
        1,
        tupleCtor(
          tupleCtor(lit(0), loc(10)),
          rec([
            ['tag', litStr('start')],
            ['ok', litBool(true)],
          ]),
        ),
        letRec(
          2,
          [
            [
              'go',
              abs(
                [3, 4],
                new S.Branch(
                  [new S.Pair(gte(loc(3), loc(0)), loc(4))],
                  app(loc(2, 'go'), [
                    add(loc(3), lit(1)),
                    new S.Branch(
                      [new S.Pair(eqInt(loc(3), lit(1)), loc(4))],
                      let_(
                        5,
                        tupleField(loc(4), 0),
                        let_(
                          6,
                          tupleField(loc(4), 1),
                          tupleCtor(
                            tupleCtor(add(tupleField(loc(5), 0), loc(3)), tupleField(loc(5), 1)),
                            rec([
                              ['tag', prop(loc(6), 'tag')],
                              ['ok', litBool(false)],
                            ]),
                          ),
                        ),
                      ),
                    ),
                  ]),
                ),
              ),
            ],
          ],
          app(loc(2, 'go'), [lit(0), loc(1)]),
        ),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [nestedInline] }]);
  const sec = php.slice(
    php.indexOf('// Demo_nestedInline'),
    php.indexOf('function majDemo_nestedmajInline('),
  );
  assert.match(sec, /\$__sr_/, 'Scalarize unboxed nested Tuple+Record inside inline LetRec loop');
  const innerLoop = sec.slice(sec.indexOf('tco_loop_'), sec.indexOf('end_branch_'));
  // Only the exit branch (before goto end_branch) may reconstruct Tuple; body has zero allocations
  const afterExit = innerLoop.slice(innerLoop.indexOf('goto end_branch_'));
  assert.doesNotMatch(
    afterExit,
    /new \\Data\\Tuple\\|\(object\)\[/,
    'zero allocations inside inner loop body',
  );

  runPhpWithStubs(
    php,
    `
$r = \\Demo\\majDemo_nestedmajInline__phpurs_exact(4, -0.0);
// i=0: sum=0, ok=false; i=1: skipped; i=2: sum=2; i=3: sum=5
if ($r->value0->value0 !== 5 || fdiv(1.0, $r->value0->value1) !== -INF || $r->value1->tag !== 'start' || $r->value1->ok !== false) {
  throw new \\Exception('nestedInline mismatch: ' . var_export($r, true));
}
`,
  );
});
