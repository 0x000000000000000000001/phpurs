// Regression tests for the LetRecLift TAST pass: lifting mutual local LetRec
// groups, local UncurriedAbs LetRec workers, wide-param workers, DictLift,
// EffectFloat, and EtaExpand of point-free partial LetRec workers.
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
  letRec,
  branch,
  fail,
  ebind,
  epure,
  defer,
  rec,
  prop,
  ctor,
  sumField,
  add,
  subInt,
  lt,
  lte,
  isTag,
  render,
  runPhp,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('LetRecLift: mutual local LetRec lifts to private module workers', () => {
  const mutualEvenOdd = new Tuple(
    'mutualEvenOdd',
    abs(
      [0],
      letRec(
        1,
        [
          [
            'isEv',
            abs(
              [2],
              branch(
                [[lte(loc(2), lit(0)), lit(1)]],
                app(loc(1, 'isOd'), [subInt(loc(2), lit(1))]),
              ),
            ),
          ],
          [
            'isOd',
            abs(
              [3],
              branch(
                [[lte(loc(3), lit(0)), lit(0)]],
                app(loc(1, 'isEv'), [subInt(loc(3), lit(1))]),
              ),
            ),
          ],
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
      letRec(
        1,
        [
          [
            'go',
            new S.UncurriedAbs(
              [new Tuple(new Just('n'), 2), new Tuple(new Just('acc'), 3)],
              branch(
                [[lt(loc(2, 'n'), lit(1)), loc(3, 'acc')]],
                uapp(loc(1, 'go'), [subInt(loc(2, 'n'), lit(1)), add(loc(3, 'acc'), loc(2, 'n'))]),
              ),
            ),
          ],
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
      letRec(
        5,
        [
          [
            'step',
            abs(
              [6, 7, 8, 9, 10],
              branch(
                [
                  [
                    lte(loc(6), lit(0)),
                    add(
                      add(add(loc(0), loc(1)), add(loc(2), loc(3))),
                      add(add(loc(4), loc(7)), add(add(loc(8), loc(9)), loc(10))),
                    ),
                  ],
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
          ],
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
      branch(
        [
          [lte(loc(0), lit(0)), defer(epure(loc(1)))],
          [
            lt(loc(0), lit(3)),
            app(v('effSkipLoop'), [subInt(loc(0), lit(1)), add(loc(1), lit(10))]),
          ],
        ],
        defer(
          ebind(
            'v',
            2,
            epure(add(loc(1), loc(0))),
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
  const effStart = php.indexOf('function majDemo_effmajSkipmajLoop__phpurs_eff(');
  const effSec = php.slice(effStart, php.indexOf('\n}\n', effStart) + 2);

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
          branch(
            [[lte(loc(0), lit(0)), loc(1)]],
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

test('LetRecLift.EtaExpand: eta-expands point-free top-level partial LetRec worker', () => {
  const nilCtor = () => ctor('Nil', 'Data.List.Types', [], 'List');
  const consCtor = (h, t) => ctor('Cons', 'Data.List.Types', [h, t], 'List');
  const rev = new Tuple(
    'rev',
    letRec(
      0,
      [
        [
          'go',
          abs(
            [1, 2],
            branch(
              [
                [
                  isTag('Cons', 'Data.List.Types', loc(2)),
                  app(loc(0, 'go'), [
                    consCtor(sumField(loc(2), 'Cons', 'List', 0, 'Data.List.Types'), loc(1)),
                    sumField(loc(2), 'Cons', 'List', 1, 'Data.List.Types'),
                  ]),
                ],
                [isTag('Nil', 'Data.List.Types', loc(2)), loc(1)],
              ],
              fail('partial'),
            ),
          ),
        ],
      ],
      app(loc(0, 'go'), [nilCtor()]),
    ),
  );
  const php = render([{ recursive: false, bindings: [rev] }]);
  assert.match(
    php,
    /function majDemo_rev__phpurs_exact\(/,
    'expected point-free rev emitted as direct fn',
  );
  assert.doesNotMatch(php, /Demo_rev_closure/, 'expected no _closure global for rev');
  runPhpWithStubs(
    php,
    `
    $nil = \\Data\\List\\Types\\Data_List_Types_Nil::$instance;
    $xs = new \\Data\\List\\Types\\Data_List_Types_Cons(1, new \\Data\\List\\Types\\Data_List_Types_Cons(2, new \\Data\\List\\Types\\Data_List_Types_Cons(3, $nil)));
    $out = \\Demo\\majDemo_rev__phpurs_exact($xs);
    $vals = [];
    while ($out instanceof \\Data\\List\\Types\\Data_List_Types_Cons) { $vals[] = $out->value0; $out = $out->value1; }
    if ($vals !== [3, 2, 1]) { throw new \\Exception('mismatch: ' . json_encode($vals)); }
    `,
  );
});

test('LetRecLift.LocalLift: lifts local helper lambdas and unlocks mutual LetRec lifting', () => {
  // Multi-use branching helper `helper` is captured by a mutual LetRec (`ping`/`pong`)
  // that also captures all 8 outer scalars (9 FVs before lifting, 8 FVs after `helper`
  // is lifted to a private worker).
  const helperBody = branch(
    [[lte(loc(8), lit(0)), subInt(subInt(loc(8), loc(0)), loc(1))]],
    add(add(loc(8), loc(0)), loc(1)),
  );
  const sum8 = add(
    loc(0),
    add(loc(1), add(loc(2), add(loc(3), add(loc(4), add(loc(5), add(loc(6), loc(7))))))),
  );
  const mutualWithHelper = new Tuple(
    'mutualWithHelper',
    abs(
      [0, 1, 2, 3, 4, 5, 6, 7],
      new S.Let(
        new Just('helper'),
        8,
        abs([8], helperBody),
        letRec(
          9,
          [
            [
              'ping',
              abs(
                [10],
                branch(
                  [[lte(loc(10), lit(0)), sum8]],
                  add(
                    add(
                      app(loc(8, 'helper'), [loc(10)]),
                      app(loc(8, 'helper'), [subInt(loc(10), lit(1))]),
                    ),
                    app(loc(9, 'pong'), [subInt(loc(10), lit(1))]),
                  ),
                ),
              ),
            ],
            [
              'pong',
              abs(
                [11],
                branch(
                  [[lte(loc(11), lit(0)), app(loc(8, 'helper'), [lit(0)])]],
                  app(loc(9, 'ping'), [subInt(loc(11), lit(1))]),
                ),
              ),
            ],
          ],
          add(app(loc(9, 'ping'), [lit(4)]), app(loc(9, 'ping'), [lit(3)])),
        ),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [mutualWithHelper] }]);
  const mainStart = php.indexOf('function majDemo_mutualmajWithmajHelper__phpurs_exact(');
  const mainSec = php.slice(mainStart, php.indexOf('\n}\n', mainStart) + 2);
  assert.doesNotMatch(
    mainSec,
    /function\(/,
    'local helper and mutual LetRec allocate zero closures',
  );
  assert.match(php, /___phpurs_lift_.*_helper\(/, 'local helper lifted to private worker');
  assert.match(php, /___phpurs_lift_.*_ping\(/, 'mutual ping lifted after helper freed FV slot');
  assert.match(php, /___phpurs_lift_.*_pong\(/, 'mutual pong lifted after helper freed FV slot');

  runPhp(
    php,
    `
// helper(k) = k > 0 ? k+3 : k-3
// ping(4) = 7+6 + ping(2) = 13 + 5+4 + ping(0) = 22 + 36 = 58
// ping(3) = 6+5 + ping(1) = 11 + 4+(-3) + pong(0) = 12 + (-3) = 9
$res = \\Demo\\majDemo_mutualmajWithmajHelper__phpurs_exact(1, 2, 3, 4, 5, 6, 7, 8);
if ($res !== 67) throw new \\Exception('mutualWithHelper=' . $res);
`,
  );
});
