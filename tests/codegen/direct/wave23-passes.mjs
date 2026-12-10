// Generalized regression tests for Wave 23 passes:
// 1. Wave 23A: Inline 1-slot ASCII cache in phpurs-strings/CodeUnits.php & StringCursor.AsciiIndex
// 2. Wave 23B: ArrayLoops.SortNub \SORT_REGULAR (Int/Bool) + sortBy key projection (asc/desc)
// 3. Wave 23C: Simplify.OrdDeforest 2-level lex Ord on Accessor paths + TAST total-order trichotomy
//              + identity closed-ADT branch collapse
// 4. Wave 23D: Post-BranchClean TailInline + BranchClean.Refine (terminating branch + closed complement)
//              + OrdSpec direct wrapper dispatch
// 5. Wave 23E: ArrayLoops.FoldScalar (record scalarization + COW snoc) + arrayBind + While LICM peel
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import * as OrdSpec from '../../../output/Phpurs.PhpPass.OrdSpec/index.js';
import * as LicmProps from '../../../output/Phpurs.PhpPass.PropPromote.LicmProps/index.js';
import * as StringCursor from '../../../output/Phpurs.PhpPass.StringCursor/index.js';
import * as TailInline from '../../../output/Phpurs.PhpPass.TailInline/index.js';
import { empty as emptyMap, fromFoldable } from '../../../output/Data.Map/index.js';
import { fromFoldable as setFromFoldable } from '../../../output/Data.Set/index.js';
import { ordString } from '../../../output/Data.Ord/index.js';
import { foldableArray } from '../../../output/Data.Foldable/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import {
  S,
  T,
  Just,
  Tuple,
  v,
  loc,
  lit,
  app,
  abs,
  rec,
  prop,
  ctor,
  productField,
  add,
  eqInt,
  gtInt,
  isTag,
  render,
  runPhpWithStubs,
  orderingStub,
  siblingPhp,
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
const ordImpl = (name, a, b) =>
  app(v(name, 'Data.Ord'), [ordCtor('LT'), ordCtor('EQ'), ordCtor('GT'), a, b]);
const nonRec = (name, expr) => ({ recursive: false, bindings: [new Tuple(name, expr)] });

const makeFile = (ns, decls) => ({
  namespace: ns,
  rawDecls: [],
  decls,
  imports: [],
  arities: emptyMap,
});

const printFile = (file) => printPhpFile(false)('')(emptyMap)(file);

test('Wave 23A: phpurs-strings ASCII 1-slot cache + StringCursor.AsciiIndex inline cache', () => {
  const fnDecl = {
    identifier: 'Demo_peekSlice',
    expression: new Ast.PhpNativeFunction(
      'Demo_peekSlice',
      [
        { name: 's', type_: 'string' },
        { name: 'i', type_: '' },
      ],
      '',
      [
        new Ast.PhpAssign(
          'ch',
          new Ast.PhpNamedCall('\\Data\\String\\CodeUnits\\phpurs_cu_char_at', [
            new Ast.PhpVar('s'),
            new Ast.PhpVar('i'),
          ]),
        ),
        new Ast.PhpAssign(
          'sub',
          new Ast.PhpCall(
            new Ast.PhpGlobalVar(new Just(['Data', 'String', 'CodeUnits']), 'slice'),
            [
              new Ast.PhpVar('i'),
              new Ast.PhpBinOp('+', new Ast.PhpVar('i'), new Ast.PhpInt(2)),
              new Ast.PhpVar('s'),
            ],
          ),
        ),
        new Ast.PhpReturn(new Ast.PhpArray([new Ast.PhpVar('ch'), new Ast.PhpVar('sub')])),
      ],
    ),
  };

  const opt = StringCursor.optimize(makeFile(['Demo'], [fnDecl]));
  const php = printFile(opt);
  assert.match(php, /__phpurs_ascii_s/, 'expected inline 1-slot ASCII cache check');
  assert.match(php, /\\substr/, 'expected inline \\substr on ASCII slice hit');

  const cuPath = siblingPhp('phpurs-strings/src/Data/String/CodeUnits.php');
  const out = runRawPhp(`<?php
eval('namespace Data\\\\String\\\\CodeUnits; $exports = []; ' . preg_replace('/^<\\?php/', '', file_get_contents('${cuPath}')));
$ascii = "hello world";
$uni = "héllo😀world";
$r1 = \\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix($ascii, \\strlen($ascii));
$cached1 = ($GLOBALS['__phpurs_ascii_s'] ?? null) === $ascii;
$r2 = \\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix($uni, 1);
$cachedUni = ($GLOBALS['__phpurs_ascii_s'] ?? null) === $uni;
$r3 = \\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix($uni, \\strlen($uni));
$stillAscii = ($GLOBALS['__phpurs_ascii_s'] ?? null) === $ascii;
echo json_encode([$r1, $cached1, $r2, $cachedUni, $r3, $stillAscii]);
`);
  assert.deepEqual(JSON.parse(out), [true, true, true, false, false, true]);
});

test('Wave 23B: ArrayLoops.SortNub uses \\SORT_REGULAR for Int and lowers sortBy key projections (asc & desc)', () => {
  const sortByAsc = abs(
    [0],
    app(v('sortBy', 'Data.Array'), [
      abs([1, 2], ordImpl('ordIntImpl', prop(loc(1), 'k'), prop(loc(2), 'k'))),
      loc(0),
    ]),
  );
  const sortByDesc = abs(
    [0],
    app(v('sortBy', 'Data.Array'), [
      abs([1, 2], ordImpl('ordIntImpl', prop(loc(2), 'k'), prop(loc(1), 'k'))),
      loc(0),
    ]),
  );
  const sortStr = abs([0], app(v('sort', 'Data.Array'), [v('ordString', 'Data.Ord'), loc(0)]));

  const php = render([
    nonRec('sortAscKey', sortByAsc),
    nonRec('sortDescKey', sortByDesc),
    nonRec('sortStr', sortStr),
  ]);

  assert.match(
    php,
    /\\array_multisort\([^;]+\\SORT_REGULAR/,
    'expected ascending array_multisort SORT_REGULAR',
  );
  assert.match(
    php,
    /\\array_multisort\([^;]+\\SORT_DESC, \\SORT_REGULAR/,
    'expected descending array_multisort',
  );
  assert.match(
    php,
    /\\sort\(\$__as_out_\d+, \\SORT_STRING\)/,
    'expected string sort to keep SORT_STRING',
  );
  assert.doesNotMatch(php, /Data_Array_sortBy/, 'expected sortBy key projections lowered inline');

  runPhpWithStubs(
    php,
    `
$orig = [
  (object)["k" => 2, "id" => "a"],
  (object)["k" => 5, "id" => "b"],
  (object)["k" => 2, "id" => "c"],
  (object)["k" => 1, "id" => "d"],
];
$asc = \\Demo\\majDemo_sortmajAscmajKey__phpurs_exact($orig);
$desc = \\Demo\\majDemo_sortmajDescmajKey__phpurs_exact($orig);
$strs = \\Demo\\majDemo_sortmajStr__phpurs_exact(["1", "01", "2", "10"]);
if (array_map(fn($o) => $o->id, $asc) !== ['d', 'a', 'c', 'b']) throw new Exception("asc fail");
if (array_map(fn($o) => $o->id, $desc) !== ['b', 'a', 'c', 'd']) throw new Exception("desc fail");
if (array_map(fn($o) => $o->id, $orig) !== ['a', 'b', 'c', 'd']) throw new Exception("cow fail");
if ($strs !== ['01', '1', '10', '2']) throw new Exception("str fail");
`,
  );
});

test('Wave 23C: Simplify.OrdDeforest lex-Ord on Accessor paths, total-order trichotomy & identity branch', () => {
  const tf = (e, idx) => productField(e, 'Tuple', idx, 'Data.Tuple');

  // 2-level lex Ord on Tuple Int String (Accessor paths)
  const cmpPair = abs(
    [0, 1],
    new S.Let(
      new Just('c1'),
      2,
      ordImpl('ordIntImpl', tf(loc(0), 0), tf(loc(1), 0)),
      new S.Let(
        new Just('c2'),
        3,
        branch(
          [
            [
              isTag('EQ', 'Data.Ordering', loc(2, 'c1')),
              ordImpl('ordStringImpl', tf(loc(0), 1), tf(loc(1), 1)),
            ],
          ],
          loc(2, 'c1'),
        ),
        branch(
          [
            [isTag('LT', 'Data.Ordering', loc(3, 'c2')), lit(-1)],
            [isTag('GT', 'Data.Ordering', loc(3, 'c2')), lit(1)],
            [isTag('EQ', 'Data.Ordering', loc(3, 'c2')), lit(0)],
          ],
          fail('exhaust'),
        ),
      ),
    ),
  );

  // min on Int variables (total-order trichotomy -> single <= ternary)
  const minInt = abs(
    [0, 1],
    new S.Let(
      new Just('c'),
      2,
      ordImpl('ordIntImpl', loc(0), loc(1)),
      branch(
        [
          [isTag('LT', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('EQ', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('GT', 'Data.Ordering', loc(2, 'c')), loc(1)],
        ],
        fail('exhaust'),
      ),
    ),
  );

  // min on Number variables (must NOT fold trichotomy due to NaN)
  const minNum = abs(
    [0, 1],
    new S.Let(
      new Just('c'),
      2,
      ordImpl('ordNumberImpl', loc(0), loc(1)),
      branch(
        [
          [isTag('LT', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('EQ', 'Data.Ordering', loc(2, 'c')), loc(0)],
          [isTag('GT', 'Data.Ordering', loc(2, 'c')), loc(1)],
        ],
        fail('exhaust'),
      ),
    ),
  );

  // Identity 2-ctor Either branch collapse
  const idEither = abs(
    [0],
    branch(
      [
        [isTag('Left', 'Data.Either', loc(0)), loc(0)],
        [isTag('Right', 'Data.Either', loc(0)), loc(0)],
      ],
      fail('exhaust'),
    ),
  );

  const php = render([
    nonRec('cmpPair', cmpPair),
    nonRec('minInt', minInt),
    nonRec('minNum', minNum),
    nonRec('idEither', idEither),
  ]);

  const cmpSlice = php.slice(php.indexOf('// Demo_cmpPair'), php.indexOf('// Demo_minInt'));
  assert.doesNotMatch(
    cmpSlice,
    /Data_Ordering_/,
    'expected lex-Ord on Tuple Accessors fully deforested',
  );
  const minIntSlice = php.slice(php.indexOf('// Demo_minInt'), php.indexOf('// Demo_minNum'));
  assert.doesNotMatch(
    minIntSlice,
    /throw new \\Exception/,
    'expected Int trichotomy folded without throw',
  );
  assert.match(minIntSlice, /<=/, 'expected merged <= comparison for minInt');
  const minNumSlice = php.slice(php.indexOf('// Demo_minNum'), php.indexOf('// Demo_idEither'));
  assert.match(
    minNumSlice,
    /throw new \\Exception/,
    'expected Number trichotomy NOT folded (NaN safety)',
  );
  const idSlice = php.slice(php.indexOf('// Demo_idEither'));
  assert.doesNotMatch(idSlice, /Data_Either_Left/, 'expected identity Either branch collapsed');

  runPhpWithStubs(
    php,
    `
$mk = fn($a, $b) => (object)["value0" => $a, "value1" => $b];
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(1, "a"), $mk(1, "b")) !== -1) throw new Exception("lt");
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(1, "b"), $mk(1, "b")) !== 0) throw new Exception("eq");
if (\\Demo\\majDemo_cmpmajPair__phpurs_exact($mk(2, "a"), $mk(1, "z")) !== 1) throw new Exception("gt");
if (\\Demo\\majDemo_minmajInt__phpurs_exact(7, 3) !== 3) throw new Exception("min1");
if (\\Demo\\majDemo_minmajInt__phpurs_exact(3, 3) !== 3) throw new Exception("min2");
if (\\Demo\\majDemo_minmajInt__phpurs_exact(2, 9) !== 2) throw new Exception("min3");
if (\\Demo\\majDemo_idmajEither__phpurs_exact("ok") !== "ok") throw new Exception("id");
`,
    orderingStub,
  );
});

test('Wave 23D: TailInline.optimizePostClean + BranchClean.Refine complement + OrdSpec wrapper dispatch', () => {
  const nodeCls = '\\Demo\\Demo_Node';
  const leafCls = '\\Demo\\Demo_Leaf';
  const family = setFromFoldable(foldableArray)(ordString)([nodeCls, leafCls]);
  const closedAdts = fromFoldable(ordString)(foldableArray)([
    new Tuple(nodeCls, family),
    new Tuple(leafCls, family),
  ]);

  const mkNode = {
    identifier: 'Demo_mkNode',
    expression: new Ast.PhpUncurriedFunction(
      'Demo_mkNode',
      [
        { name: 'k', type_: '' },
        { name: 'l', type_: '' },
        { name: 'r', type_: '' },
      ],
      '',
      [
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('l'), nodeCls),
          [
            new Ast.PhpIf(
              new Ast.PhpInstanceOf(new Ast.PhpVar('r'), nodeCls),
              [
                new Ast.PhpReturn(
                  new Ast.PhpNew(nodeCls, [new Ast.PhpInt(2), new Ast.PhpVar('k')]),
                ),
              ],
              [],
            ),
            new Ast.PhpReturn(new Ast.PhpNew(nodeCls, [new Ast.PhpInt(1), new Ast.PhpVar('k')])),
          ],
          [],
        ),
        new Ast.PhpReturn(new Ast.PhpNew(nodeCls, [new Ast.PhpInt(0), new Ast.PhpVar('k')])),
      ],
    ),
  };

  const bal = {
    identifier: 'Demo_bal',
    expression: new Ast.PhpUncurriedFunction(
      'Demo_bal',
      [
        { name: 'k', type_: '' },
        { name: 'l', type_: '' },
        { name: 'r', type_: '' },
      ],
      '',
      [
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('l'), nodeCls),
          [
            new Ast.PhpIf(
              new Ast.PhpInstanceOf(new Ast.PhpVar('r'), nodeCls),
              [
                new Ast.PhpIf(
                  new Ast.PhpBinOp('>', new Ast.PhpVar('k'), new Ast.PhpInt(100)),
                  [
                    new Ast.PhpReturn(
                      new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mkNode'), [
                        new Ast.PhpVar('k'),
                        new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mkNode'), [
                          new Ast.PhpVar('k'),
                          new Ast.PhpVar('l'),
                          new Ast.PhpVar('r'),
                        ]),
                        new Ast.PhpVar('r'),
                      ]),
                    ),
                  ],
                  [],
                ),
                new Ast.PhpReturn(
                  new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mkNode'), [
                    new Ast.PhpVar('k'),
                    new Ast.PhpVar('l'),
                    new Ast.PhpVar('r'),
                  ]),
                ),
              ],
              [],
            ),
            new Ast.PhpReturn(
              new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mkNode'), [
                new Ast.PhpVar('k'),
                new Ast.PhpVar('l'),
                new Ast.PhpVar('r'),
              ]),
            ),
          ],
          [],
        ),
        new Ast.PhpReturn(new Ast.PhpNew(nodeCls, [new Ast.PhpInt(0), new Ast.PhpVar('k')])),
      ],
    ),
  };

  const post = BranchClean.optimize(closedAdts)(
    TailInline.optimizePostClean(makeFile(['Demo'], [mkNode, bal])),
  );
  const php = printFile(post);
  const balSlice = php.slice(php.indexOf('// Demo_bal'));
  assert.match(
    balSlice,
    /new \\Demo\\Demo_Node\(2,/,
    'expected Node+Node balanced path refined to 1 line',
  );
  assert.match(
    balSlice,
    /new \\Demo\\Demo_Node\(1,/,
    'expected Node+Leaf fallthrough path refined to 1 line',
  );
  assert.match(balSlice, /Demo_mkNode/, 'expected nested-call cold arm NOT bloated');

  const goDecl = {
    identifier: 'Demo_go',
    expression: new Ast.PhpPrivateFunction(
      'Demo_go',
      [
        { name: 'c', type_: '' },
        { name: 'k', type_: '' },
        { name: 'm', type_: '' },
      ],
      '',
      [
        new Ast.PhpLabel('tco_loop_Demo_go'),
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('m'), nodeCls),
          [
            new Ast.PhpAssign(
              'ord',
              new Ast.PhpCall(new Ast.PhpVar('c'), [
                new Ast.PhpVar('k'),
                new Ast.PhpPropertyAccess(new Ast.PhpVar('m'), 'value0'),
              ]),
            ),
            new Ast.PhpIf(
              new Ast.PhpInstanceOf(new Ast.PhpVar('ord'), '\\Data\\Ordering\\Data_Ordering_LT'),
              [
                new Ast.PhpAssign('m', new Ast.PhpPropertyAccess(new Ast.PhpVar('m'), 'value1')),
                new Ast.PhpGoto('tco_loop_Demo_go'),
              ],
              [],
            ),
            new Ast.PhpReturn(new Ast.PhpBoolean(true)),
          ],
          [],
        ),
        new Ast.PhpReturn(new Ast.PhpBoolean(false)),
      ],
    ),
  };
  const wrapDecl = {
    identifier: 'Demo_member',
    expression: new Ast.PhpNativeFunction(
      'Demo_member',
      [
        { name: 'dict', type_: '' },
        { name: 'k', type_: '' },
        { name: 'm', type_: '' },
      ],
      '',
      [
        new Ast.PhpAssign('c', new Ast.PhpRecordAccess(new Ast.PhpVar('dict'), 'compare')),
        new Ast.PhpReturn(
          new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'go'), [
            new Ast.PhpVar('c'),
            new Ast.PhpVar('k'),
            new Ast.PhpVar('m'),
          ]),
        ),
      ],
    ),
  };
  const ordOpt = OrdSpec.optimize(makeFile(['Demo'], [goDecl, wrapDecl]));
  const ordPhp = printFile(ordOpt);
  const memberSlice = ordPhp.slice(ordPhp.indexOf('// Demo_member'));
  assert.match(
    memberSlice,
    /__phpurs_ord_native/,
    'expected wrapper to dispatch directly to ord_native clone',
  );
});

test('Wave 23E: FoldScalar (record scalarization + COW snoc), arrayBind, and While LICM peeling', () => {
  const foldRec = abs(
    [0],
    app(v('foldlArray', 'Data.Foldable'), [
      abs(
        [1, 2],
        branch(
          [[eqInt(loc(2), lit(0)), loc(1)]],
          rec([
            ['a', prop(loc(1), 'b')],
            ['b', add(prop(loc(1), 'a'), loc(2))],
            ['ys', app(v('snoc', 'Data.Array'), [prop(loc(1), 'ys'), loc(2)])],
          ]),
        ),
      ),
      rec([
        ['a', lit(1)],
        ['b', lit(2)],
        ['ys', new S.Lit(new T.LitArray([]))],
      ]),
      loc(0),
    ]),
  );

  const foldSnoc = abs(
    [0, 1],
    app(v('foldlArray', 'Data.Foldable'), [
      abs(
        [2, 3],
        branch([[gtInt(loc(3), lit(0)), app(v('snoc', 'Data.Array'), [loc(2), loc(3)])]], loc(2)),
      ),
      loc(0),
      loc(1),
    ]),
  );

  const flatBind = abs(
    [0],
    app(v('arrayBind', 'Control.Bind'), [
      loc(0),
      abs([1], new S.Lit(new T.LitArray([loc(1), add(loc(1), lit(10))]))),
    ]),
  );

  const php = render([
    nonRec('foldRec', foldRec),
    nonRec('foldSnoc', foldSnoc),
    nonRec('flatBind', flatBind),
  ]);

  const foldRecSlice = php.slice(
    php.indexOf('// Demo_foldRec'),
    php.indexOf('function majDemo_foldmajRec('),
  );
  const whileBody = foldRecSlice.slice(
    foldRecSlice.indexOf('while'),
    foldRecSlice.indexOf('return (object)'),
  );
  assert.doesNotMatch(
    whileBody,
    /\(object\)\[/,
    'expected zero record allocations inside scalarized foldl loop',
  );
  assert.doesNotMatch(
    whileBody,
    /Data_Array_snoc/,
    'expected in-place COW push inside scalarized foldl',
  );

  const foldSnocSlice = php.slice(php.indexOf('// Demo_foldSnoc'), php.indexOf('// Demo_flatBind'));
  assert.doesNotMatch(foldSnocSlice, /Data_Array_snoc/, 'expected direct [] push in snoc foldl');

  const bindSlice = php.slice(php.indexOf('// Demo_flatBind'));
  assert.doesNotMatch(bindSlice, /arraymajBind/, 'expected Control.Bind.arrayBind lowered inline');

  runPhpWithStubs(
    php,
    `
$r = \\Demo\\majDemo_foldmajRec__phpurs_exact([3, 0, 5]);
$shared = [99];
$s = \\Demo\\majDemo_foldmajSnoc__phpurs_exact($shared, [-1, 4, 0, 7]);
$b = \\Demo\\majDemo_flatmajBind__phpurs_exact([1, 2, 3]);
if ($r->a !== 4 || $r->b !== 7 || $r->ys !== [3, 5]) throw new Exception("rec fail");
if ($shared !== [99]) throw new Exception("cow fail");
if ($s !== [99, 4, 7]) throw new Exception("snoc fail");
if ($b !== [1, 11, 2, 12, 3, 13]) throw new Exception("bind fail");
`,
  );

  const licmWhile = [
    new Ast.PhpAssign('__phpurs_licm_0', Ast.PhpNull.value),
    new Ast.PhpAssign('i', new Ast.PhpInt(0)),
    new Ast.PhpWhile(new Ast.PhpBinOp('<', new Ast.PhpVar('i'), new Ast.PhpVar('n')), [
      new Ast.PhpIf(
        new Ast.PhpBinOp('===', new Ast.PhpVar('__phpurs_licm_0'), Ast.PhpNull.value),
        [new Ast.PhpAssign('__phpurs_licm_0', new Ast.PhpInt(42))],
        [],
      ),
      new Ast.PhpAssign('i', new Ast.PhpBinOp('+', new Ast.PhpVar('i'), new Ast.PhpInt(1))),
    ]),
    new Ast.PhpReturn(new Ast.PhpVar('__phpurs_licm_0')),
  ];
  const peeled = LicmProps.peelLicmInits(licmWhile);
  const peeledPhp = printFile(
    makeFile(
      ['Demo'],
      [
        {
          identifier: 'Demo_w',
          expression: new Ast.PhpPrivateFunction('Demo_w', [{ name: 'n', type_: '' }], '', peeled),
        },
      ],
    ),
  );
  const wLoop = peeledPhp.slice(peeledPhp.indexOf('while'));
  assert.doesNotMatch(wLoop, /=== null/, 'expected LICM null guard peeled out of PhpWhile loop');
});
