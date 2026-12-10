// Generalized regression tests for Wave 22 passes:
// 1. TailInline on PhpUncurriedFunction + PhpStaticProp & BranchClean.Refine path-sensitive
//    closed-ADT instanceof refinement (copy/new propagation, dead sibling pruning, invalidation)
// 2. BranchClean multi-assignment tail-branch slot elimination (ReturnUnbox out-params)
// 3. ArrayLoops.SortNub direct Data.Array.sort / sortBy (\sort, \rsort, COW immutability, Number refusal)
// 4. EffectLoops.FoldM.translateTraverseEffect (Effect/ST traverseArrayImpl inline + dynamic)
// 5. LetRecLift.tryEtaPartialTopLetRec (point-free top-level partial LetRec worker eta-expansion)
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import * as TailInline from '../../../output/Phpurs.PhpPass.TailInline/index.js';
import { empty as emptyMap, fromFoldable } from '../../../output/Data.Map/index.js';
import { fromFoldable as setFromFoldable } from '../../../output/Data.Set/index.js';
import { ordString } from '../../../output/Data.Ord/index.js';
import { foldableArray } from '../../../output/Data.Foldable/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';
import {
  S,
  T,
  Just,
  Tuple,
  v,
  loc,
  lit,
  app,
  uapp,
  abs,
  prop,
  ctor,
  sumField,
  add,
  isTag,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

const runRawPhp = (code) => {
  const res = spawnSync('php', ['-d', 'xdebug.mode=off', '-d', 'opcache.enable_cli=0'], {
    input: code,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

const ordCtor = (name) => ctor(name, 'Data.Ordering', [], 'Ordering');
const branch = (pairs, def) =>
  new S.Branch(
    pairs.map(([c, b]) => new S.Pair(c, b)),
    def,
  );
const fail = (msg) => new S.Fail(msg);

test('TailInline (PhpUncurriedFunction) + BranchClean.Refine: inlines leaf Fn2 and prunes known instanceof', () => {
  const mkNodeFn = new Ast.PhpUncurriedFunction(
    'Demo_mkNode',
    [
      { name: 'l', type_: '' },
      { name: 'r', type_: '' },
    ],
    '',
    [
      new Ast.PhpIf(
        new Ast.PhpInstanceOf(new Ast.PhpVar('l'), '\\Demo\\Node'),
        [
          new Ast.PhpIf(
            new Ast.PhpInstanceOf(new Ast.PhpVar('r'), '\\Demo\\Node'),
            [
              new Ast.PhpReturn(
                new Ast.PhpBinOp(
                  '+',
                  new Ast.PhpPropertyAccess(new Ast.PhpVar('l'), 'value0'),
                  new Ast.PhpPropertyAccess(new Ast.PhpVar('r'), 'value0'),
                ),
              ),
            ],
            [],
          ),
          new Ast.PhpIf(
            new Ast.PhpInstanceOf(new Ast.PhpVar('r'), '\\Demo\\Leaf'),
            [new Ast.PhpReturn(new Ast.PhpPropertyAccess(new Ast.PhpVar('l'), 'value0'))],
            [],
          ),
          new Ast.PhpThrow(new Ast.PhpString('Failed')),
        ],
        [],
      ),
      new Ast.PhpIf(
        new Ast.PhpInstanceOf(new Ast.PhpVar('l'), '\\Demo\\Leaf'),
        [new Ast.PhpReturn(new Ast.PhpInt(0))],
        [],
      ),
      new Ast.PhpThrow(new Ast.PhpString('Failed')),
    ],
  );
  const callerFn = new Ast.PhpUncurriedFunction(
    'Demo_combine',
    [
      { name: 'a', type_: '' },
      { name: 'b', type_: '' },
    ],
    '',
    [
      new Ast.PhpIf(
        new Ast.PhpInstanceOf(new Ast.PhpVar('a'), '\\Demo\\Node'),
        [
          new Ast.PhpIf(
            new Ast.PhpInstanceOf(new Ast.PhpVar('b'), '\\Demo\\Node'),
            [
              new Ast.PhpReturn(
                new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mkNode'), [
                  new Ast.PhpVar('a'),
                  new Ast.PhpVar('b'),
                ]),
              ),
            ],
            [],
          ),
          new Ast.PhpIf(
            new Ast.PhpInstanceOf(new Ast.PhpVar('b'), '\\Demo\\Leaf'),
            [
              new Ast.PhpReturn(
                new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mkNode'), [
                  new Ast.PhpVar('a'),
                  new Ast.PhpVar('b'),
                ]),
              ),
            ],
            [],
          ),
          new Ast.PhpThrow(new Ast.PhpString('Failed')),
        ],
        [],
      ),
      new Ast.PhpReturn(new Ast.PhpInt(-1)),
    ],
  );
  // Invalidation check: reassigning $x inside branch must NOT keep stale Node class
  const invalidateFn = new Ast.PhpNativeFunction(
    'Demo_rebind',
    [
      { name: 'x', type_: '' },
      { name: 'y', type_: '' },
    ],
    '',
    [
      new Ast.PhpIf(
        new Ast.PhpInstanceOf(new Ast.PhpVar('x'), '\\Demo\\Node'),
        [
          new Ast.PhpAssign('x', new Ast.PhpVar('y')),
          new Ast.PhpIf(
            new Ast.PhpInstanceOf(new Ast.PhpVar('x'), '\\Demo\\Leaf'),
            [new Ast.PhpReturn(new Ast.PhpInt(99))],
            [],
          ),
          new Ast.PhpReturn(new Ast.PhpPropertyAccess(new Ast.PhpVar('x'), 'value0')),
        ],
        [],
      ),
      new Ast.PhpReturn(new Ast.PhpInt(0)),
    ],
  );
  const file = {
    namespace: ['Demo'],
    rawDecls: [],
    decls: [
      { identifier: 'Demo_mkNode', expression: mkNodeFn },
      { identifier: 'Demo_combine', expression: callerFn },
      { identifier: 'Demo_rebind', expression: invalidateFn },
    ],
    imports: [],
    arities: emptyMap,
  };
  const treeFamily = setFromFoldable(foldableArray)(ordString)(['\\Demo\\Node', '\\Demo\\Leaf']);
  const closedAdts = fromFoldable(ordString)(foldableArray)([
    new Tuple('\\Demo\\Node', treeFamily),
    new Tuple('\\Demo\\Leaf', treeFamily),
  ]);
  const inlined = TailInline.optimize(file);
  const cleaned = BranchClean.optimize(closedAdts)(inlined);
  const php = printPhpFile(false)('')(emptyMap)(cleaned);
  const combineSlice = php.slice(
    php.indexOf('function majDemo_combine'),
    php.indexOf('function majDemo_rebind'),
  );
  assert.doesNotMatch(combineSlice, /majDemo_mkmajNode/, 'expected uncurried mkNode tail-inlined');
  const instanceofCount = (combineSlice.match(/instanceof/g) || []).length;
  assert.equal(instanceofCount, 3, 'expected all redundant inlined instanceof checks pruned');

  const cleanMod = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace Demo;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/m, '');
  const out = runRawPhp(`<?php
namespace Demo {
  final class Leaf { public static $instance; }
  Leaf::$instance = new Leaf();
  final class Node { public function __construct(public $value0) {} }
  ${cleanMod}
}
namespace {
  $n1 = new \\Demo\\Node(10);
  $n2 = new \\Demo\\Node(25);
  $lf = \\Demo\\Leaf::$instance;
  echo json_encode([
    \\Demo\\majDemo_combine($n1, $n2),
    \\Demo\\majDemo_combine($n1, $lf),
    \\Demo\\majDemo_combine($lf, $n2),
    \\Demo\\majDemo_rebind($n1, $lf),
    \\Demo\\majDemo_rebind($n1, $n2),
  ]);
}
`);
  assert.deepEqual(JSON.parse(out), [35, 10, -1, 99, 25]);
});

test('BranchClean: eliminates multi-assignment tail-branch slots (ReturnUnbox out-params)', () => {
  const body = [
    new Ast.PhpAssign('__t0', Ast.PhpNull.value),
    new Ast.PhpIf(
      new Ast.PhpBinOp('<', new Ast.PhpVar('x'), new Ast.PhpInt(0)),
      [
        new Ast.PhpAssign('__t0', new Ast.PhpInt(-1)),
        new Ast.PhpAssign(
          '__phpurs_ro_1',
          new Ast.PhpBinOp('-', new Ast.PhpInt(0), new Ast.PhpVar('x')),
        ),
        new Ast.PhpGoto('end_branch_0'),
      ],
      [],
    ),
    new Ast.PhpAssign('__t0', new Ast.PhpInt(1)),
    new Ast.PhpAssign('__phpurs_ro_1', new Ast.PhpVar('x')),
    new Ast.PhpLabel('end_branch_0'),
    new Ast.PhpReturn(new Ast.PhpVar('__t0')),
  ];
  const file = {
    namespace: ['SlotTest'],
    rawDecls: [],
    decls: [
      {
        identifier: 'SlotTest_split',
        expression: new Ast.PhpUncurriedFunction(
          'SlotTest_split',
          [
            { name: 'x', type_: 'int' },
            { name: '&__phpurs_ro_1', type_: '' },
          ],
          '',
          body,
        ),
      },
    ],
    imports: [],
    arities: emptyMap,
  };
  const opt = BranchClean.optimize(emptyMap)(file);
  const php = printPhpFile(false)('')(emptyMap)(opt);
  assert.doesNotMatch(php, /end_branch_0/, 'expected tail branch slot and label eliminated');
  assert.doesNotMatch(php, /\$__t0/, 'expected __t0 eliminated');
});

test('ArrayLoops.SortNub: lowers Data.Array.sort and sortBy (asc/desc) with COW immutability and Number refusal', () => {
  const sortInts = new Tuple(
    'sortInts',
    abs([0], app(v('sort', 'Data.Array'), [v('ordInt', 'Data.Ord'), loc(0)])),
  );
  const sortStrs = new Tuple(
    'sortStrs',
    abs(
      [0],
      app(v('sortBy', 'Data.Array'), [
        app(v('ordStringImpl', 'Data.Ord'), [ordCtor('LT'), ordCtor('EQ'), ordCtor('GT')]),
        loc(0),
      ]),
    ),
  );
  const sortDescInts = new Tuple(
    'sortDescInts',
    abs(
      [0],
      app(v('sortBy', 'Data.Array'), [
        abs(
          [1, 2],
          app(v('ordIntImpl', 'Data.Ord'), [
            ordCtor('LT'),
            ordCtor('EQ'),
            ordCtor('GT'),
            loc(2),
            loc(1),
          ]),
        ),
        loc(0),
      ]),
    ),
  );
  const sortNums = new Tuple(
    'sortNums',
    abs([0], app(v('sort', 'Data.Array'), [v('ordNumber', 'Data.Ord'), loc(0)])),
  );
  const php = render([
    { recursive: false, bindings: [sortInts] },
    { recursive: false, bindings: [sortStrs] },
    { recursive: false, bindings: [sortDescInts] },
    { recursive: false, bindings: [sortNums] },
  ]);
  assert.match(php, /\\sort\(\$__as_out_\d+, \\SORT_REGULAR\)/, 'expected regular int sort');
  assert.match(php, /\\sort\(\$__as_out_\d+, \\SORT_STRING\)/, 'expected string sort');
  assert.match(
    php,
    /\\rsort\(\$__as_out_\d+, \\SORT_REGULAR\)/,
    'expected reversed regular int rsort',
  );
  const sortNumsSlice = php.slice(php.indexOf('majDemo_sortmajNums'));
  assert.doesNotMatch(sortNumsSlice, /\\sort\(/, 'expected ordNumber refused from native \\sort');

  runPhpWithStubs(
    php,
    `
    $orig = [4, 1, 3, 2];
    $s1 = \\Demo\\majDemo_sortmajInts__phpurs_exact($orig);
    $s2 = \\Demo\\majDemo_sortmajDescmajInts__phpurs_exact($orig);
    $s3 = \\Demo\\majDemo_sortmajStrs__phpurs_exact(['b', 'a', 'c']);
    if ($orig !== [4, 1, 3, 2]) { throw new \\Exception('mutated input!'); }
    if ([$s1, $s2, $s3] !== [[1, 2, 3, 4], [4, 3, 2, 1], ['a', 'b', 'c']]) {
      throw new \\Exception('mismatch: ' . json_encode([$s1, $s2, $s3]));
    }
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

test('LetRecLift.tryEtaPartialTopLetRec: eta-expands point-free top-level partial LetRec worker', () => {
  const nilCtor = () => ctor('Nil', 'Data.List.Types', [], 'List');
  const consCtor = (h, t) => ctor('Cons', 'Data.List.Types', [h, t], 'List');
  const rev = new Tuple(
    'rev',
    new S.LetRec(
      0,
      [
        new Tuple(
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
        ),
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
