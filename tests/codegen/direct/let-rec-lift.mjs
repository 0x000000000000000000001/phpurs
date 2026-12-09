// Regression tests for the LetRecLift TAST pass: lifting mutual local LetRec
// groups and local UncurriedAbs LetRec workers into private module functions.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Just,
  Tuple,
  v,
  loc,
  lit,
  app,
  uapp,
  abs,
  rec,
  prop,
  add,
  subInt,
  lt,
  lte,
  eqInt,
  render,
  runPhp,
} from '../fixtures/tast-builders.mjs';

test('LetRecLift: mutual local LetRec lifts to private module workers', () => {
  const mutualEvenOdd = new Tuple(
    'mutualEvenOdd',
    abs(
      [0],
      new S.LetRec(
        1,
        [
          new Tuple(
            'isEv',
            abs(
              [2],
              new S.Branch(
                [new S.Pair(lte(loc(2), lit(0)), lit(1))],
                app(loc(1, 'isOd'), [subInt(loc(2), lit(1))]),
              ),
            ),
          ),
          new Tuple(
            'isOd',
            abs(
              [3],
              new S.Branch(
                [new S.Pair(lte(loc(3), lit(0)), lit(0))],
                app(loc(1, 'isEv'), [subInt(loc(3), lit(1))]),
              ),
            ),
          ),
        ],
        app(loc(1, 'isEv'), [loc(0)]),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [mutualEvenOdd] }]);
  assert.match(php, /__phpurs_lift_/, 'mutual local LetRec lifted to private module workers');

  runPhp(
    php,
    `
if (\\Demo\\majDemo_mutualmajEvenmajOdd(10) !== 1 || \\Demo\\majDemo_mutualmajEvenmajOdd(11) !== 0) {
  throw new \\Exception('mutualEvenOdd');
}
`,
  );
});

test('LetRecLift: local UncurriedAbs LetRec lifts to top-level worker', () => {
  const uncurriedLift = new Tuple(
    'uncurriedLift',
    abs(
      [0],
      new S.LetRec(
        1,
        [
          new Tuple(
            'go',
            new S.UncurriedAbs(
              [new Tuple(new Just('n'), 2), new Tuple(new Just('acc'), 3)],
              new S.Branch(
                [new S.Pair(lt(loc(2, 'n'), lit(1)), loc(3, 'acc'))],
                uapp(loc(1, 'go'), [subInt(loc(2, 'n'), lit(1)), add(loc(3, 'acc'), loc(2, 'n'))]),
              ),
            ),
          ),
        ],
        uapp(loc(1, 'go'), [loc(0), lit(0)]),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [uncurriedLift] }]);
  assert.match(php, /___phpurs_lift_.*_go/, 'UncurriedAbs LetRec lifted to top-level worker');

  runPhp(
    php,
    `
if (\\Demo\\majDemo_uncurriedmajLift(10) !== 55) throw new \\Exception('uncurriedLift');
`,
  );
});

test('LetRecLift: wide-param worker lifting and branch EffectDefer floating with Effect TCO', () => {
  // 10 total params (5 captured + 5 own) exceeds legacy 8-param cap and lifts cleanly.
  const wideLift = new Tuple(
    'wideLift',
    abs(
      [0, 1, 2, 3, 4],
      new S.LetRec(
        5,
        [
          new Tuple(
            'step',
            abs(
              [6, 7, 8, 9, 10],
              new S.Branch(
                [
                  new S.Pair(
                    lte(loc(6), lit(0)),
                    add(
                      add(add(loc(0), loc(1)), add(loc(2), loc(3))),
                      add(add(loc(4), loc(7)), add(add(loc(8), loc(9)), loc(10))),
                    ),
                  ),
                ],
                app(loc(5, 'step'), [
                  subInt(loc(6), lit(1)),
                  add(loc(7), lit(1)),
                  loc(8),
                  loc(9),
                  loc(10),
                ]),
              ),
            ),
          ),
        ],
        add(
          app(loc(5, 'step'), [lit(3), lit(1), lit(2), lit(3), lit(4)]),
          app(loc(5, 'step'), [lit(1), lit(0), lit(0), lit(0), lit(0)]),
        ),
      ),
    ),
  );

  // Recursive Effect function whose pure-condition Branch mixes EffectPure,
  // direct self-effect-tail-call, and EffectDefer (EffectBind ... self-call).
  const effSkipLoop = new Tuple(
    'effSkipLoop',
    abs(
      [0, 1],
      new S.Branch(
        [
          new S.Pair(lte(loc(0), lit(0)), new S.EffectDefer(new S.EffectPure(loc(1)))),
          new S.Pair(
            lt(loc(0), lit(3)),
            app(v('effSkipLoop'), [subInt(loc(0), lit(1)), add(loc(1), lit(10))]),
          ),
        ],
        new S.EffectDefer(
          new S.EffectBind(
            new Just('v'),
            2,
            new S.EffectPure(add(loc(1), loc(0))),
            app(v('effSkipLoop'), [subInt(loc(0), lit(1)), loc(2, 'v')]),
          ),
        ),
      ),
    ),
  );

  const php = render([
    { recursive: false, bindings: [wideLift] },
    { recursive: true, bindings: [effSkipLoop] },
  ]);
  const wideSec = php.slice(0, php.indexOf('// Demo_effSkipLoop'));
  const effSec = php.slice(
    php.indexOf('function majDemo_effmajSkipmajLoop__phpurs_exact'),
    php.indexOf('function majDemo_effmajSkipmajLoop('),
  );

  assert.match(wideSec, /___phpurs_lift_.*_step/, '10-param LetRec lifted to module worker');
  assert.match(effSec, /tco_loop_Demo_effSkipLoop/, 'floated branch EffectDefer uses Effect TCO');
  assert.doesNotMatch(
    effSec.slice(effSec.indexOf('tco_loop_Demo_effSkipLoop')),
    /majDemo_effmajSkipmajLoop__phpurs_exact/,
    'both self-effect tail arms jump via goto without recursive call',
  );

  runPhp(
    php,
    `
// wideLift(1,2,3,4,5) = (15 + 4 + 2 + 3 + 4) + (15 + 1) = 44
if (\\Demo\\majDemo_widemajLift(1, 2, 3, 4, 5) !== 44) throw new \\Exception('wideLift');
// effSkipLoop(5, 0): 5->+5, 4->+4, 3->+3, 2->+10, 1->+10 = 32
$eff = \\Demo\\majDemo_effmajSkipmajLoop(5, 0);
if ($eff() !== 32) throw new \\Exception('effSkipLoop');
`,
  );
});

test('LetRecLift.DictLift: lifts recursive dictionary record methods to direct functions', () => {
  const recDict = new Tuple(
    'recDict',
    rec([
      [
        'step',
        abs(
          [0, 1],
          new S.Branch(
            [new S.Pair(lte(loc(0), lit(0)), loc(1))],
            app(prop(v('recDict'), 'step'), [subInt(loc(0), lit(1)), add(loc(1), loc(0))]),
          ),
        ),
      ],
    ]),
  );

  const useDict = new Tuple('useDict', abs([0], app(prop(v('recDict'), 'step'), [loc(0), lit(0)])));

  const php = render([
    { recursive: true, bindings: [recDict] },
    { recursive: false, bindings: [useDict] },
  ]);

  assert.match(php, /___phpurs_lift_\d+_dict_recmajDict_step__phpurs_exact/, 'dict method lifted');
  assert.match(
    php,
    /tco_loop_Demo___phpurs_lift_\d+_dict_recDict_step/,
    'lifted recursive method gets TCO',
  );
  const useSec = php.slice(php.indexOf('// Demo_useDict'));
  assert.doesNotMatch(
    useSec,
    /->\{'step'\}/,
    'intra-module caller uses direct function, not dict prop',
  );

  runPhp(
    php,
    `
if (\\Demo\\majDemo_usemajDict(10) !== 55) throw new \\Exception('useDict');
// External callers still access the dictionary property seamlessly.
if (($GLOBALS['Demo_recDict']->step)(6, 0) !== 21) throw new \\Exception('external dict');
`,
  );
});
