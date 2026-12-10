// Generalized regression tests for Wave 24 passes:
// 1. Wave 24A: StringCursor.AsciiIndex preserves RegexCursor loops + CodeUnits.take inline ASCII cache
// 2. Wave 24B: TailInline admits Failed-pattern-match PhpRaw + zero-copy PhpVar substitution post-clean
// 3. Wave 24C: Simplify.PartialHof top-level HOF specialization + ArrayLoops.Unfold direct global call
// 4. Wave 24D: BranchClean.TcoTemps pure-prefix scheduling + BranchClean.SnocCow COW append
//              + FoldScalar non-capturing LetRec support
// 5. Wave 24E: Simplify.OrdDeforest drops redundant 3rd arm on total-order lex Ord (refusing Number)
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import * as RegexCursor from '../../../output/Phpurs.PhpPass.StringCursor.RegexCursor/index.js';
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
const subInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpSubtract.value), a, b));

const makeFile = (ns, decls) => ({
  namespace: ns,
  rawDecls: [],
  decls,
  imports: [],
  arities: emptyMap,
});

const printFile = (file) => printPhpFile(false)('')(emptyMap)(file);

test('Wave 24A: StringCursor.AsciiIndex leaves RegexCursor loops untouched and caches CodeUnits.take', () => {
  const regexDecl = {
    identifier: 'Demo_tok',
    expression: new Ast.PhpNativeFunction(
      'Demo_tok',
      [
        { name: 're', type_: '' },
        { name: 'rem', type_: '' },
        { name: 'acc', type_: '' },
      ],
      'int',
      [
        new Ast.PhpLabel('tco_loop_Demo_tok'),
        new Ast.PhpIf(
          new Ast.PhpBinOp('===', new Ast.PhpVar('rem'), new Ast.PhpString('')),
          [new Ast.PhpReturn(new Ast.PhpVar('acc'))],
          [],
        ),
        new Ast.PhpAssign(
          'm',
          new Ast.PhpNamedCall('\\Data\\String\\Regex\\phpurs_regex_match', [
            new Ast.PhpVar('re'),
            new Ast.PhpVar('rem'),
          ]),
        ),
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('m'), '\\Data\\Maybe\\Data_Maybe_Just'),
          [
            new Ast.PhpAssign(
              'g0',
              new Ast.PhpArrayIndex(
                new Ast.PhpPropertyAccess(new Ast.PhpVar('m'), 'value0'),
                new Ast.PhpInt(0),
              ),
            ),
            new Ast.PhpIf(
              new Ast.PhpInstanceOf(new Ast.PhpVar('g0'), '\\Data\\Maybe\\Data_Maybe_Just'),
              [
                new Ast.PhpAssign(
                  'len',
                  new Ast.PhpNamedCall('\\Data\\String\\CodeUnits\\phpurs_cu_length', [
                    new Ast.PhpPropertyAccess(new Ast.PhpVar('g0'), 'value0'),
                  ]),
                ),
                new Ast.PhpIf(
                  new Ast.PhpBinOp('>', new Ast.PhpVar('len'), new Ast.PhpInt(0)),
                  [
                    new Ast.PhpAssign(
                      'rem',
                      new Ast.PhpNamedCall('\\Data\\String\\CodeUnits\\phpurs_cu_drop', [
                        new Ast.PhpVar('rem'),
                        new Ast.PhpVar('len'),
                      ]),
                    ),
                    new Ast.PhpAssign(
                      'acc',
                      new Ast.PhpBinOp('+', new Ast.PhpVar('acc'), new Ast.PhpVar('len')),
                    ),
                    new Ast.PhpGoto('tco_loop_Demo_tok'),
                  ],
                  [],
                ),
                new Ast.PhpReturn(new Ast.PhpVar('acc')),
              ],
              [],
            ),
            new Ast.PhpReturn(new Ast.PhpVar('acc')),
          ],
          [],
        ),
        new Ast.PhpReturn(new Ast.PhpVar('acc')),
      ],
    ),
  };

  const afterStringCursor = StringCursor.optimize(makeFile(['Demo'], [regexDecl]));
  const afterRegexCursor = RegexCursor.optimize(afterStringCursor);
  const regexPhp = printFile(afterRegexCursor);
  assert.match(
    regexPhp,
    /__rc_off/,
    'RegexCursor fires after StringCursor without drop interference',
  );

  const takeDecl = {
    identifier: 'Demo_takeWrap',
    expression: new Ast.PhpNativeFunction(
      'Demo_takeWrap',
      [
        { name: 'n', type_: '' },
        { name: 's', type_: '' },
      ],
      '',
      [
        new Ast.PhpReturn(
          new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Data', 'String', 'CodeUnits']), 'take'), [
            new Ast.PhpVar('n'),
            new Ast.PhpVar('s'),
          ]),
        ),
      ],
    ),
  };
  const takePhp = printFile(StringCursor.optimize(makeFile(['Demo'], [takeDecl])));
  assert.match(takePhp, /__phpurs_ascii_s/, 'CodeUnits.take emits inline ASCII cache check');
  assert.match(
    takePhp,
    /\\substr\(\$s, 0, \$n\)/,
    'CodeUnits.take uses \\substr on cached ASCII strings',
  );

  const cuPath = siblingPhp('phpurs-strings/src/Data/String/CodeUnits.php');
  const takeBody = takePhp
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace\s+[^;]+;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/gm, '');
  const cuExtra = `
function majData_majString_majCodemajUnits_take__phpurs_exact(int $n, string $s): string {
  return $n <= 0 ? '' : phpurs_cu_slice($s, 0, $n);
}
function majData_majString_majCodemajUnits_take($n, $s = null) {
  return majData_majString_majCodemajUnits_take__phpurs_exact($n, $s);
}
$GLOBALS['Data_String_CodeUnits_take'] = majData_majString_majCodemajUnits_take(...);
`;
  const cuExtraB64 = Buffer.from(cuExtra).toString('base64');
  const takeBodyB64 = Buffer.from(takeBody).toString('base64');
  const out = runRawPhp(`<?php
eval('namespace Data\\\\String\\\\CodeUnits; $exports = []; ' . preg_replace('/^<\\?php/', '', file_get_contents('${cuPath}')));
eval('namespace Data\\\\String\\\\CodeUnits; ' . base64_decode('${cuExtraB64}'));
eval('namespace Demo; ' . base64_decode('${takeBodyB64}'));
$ascii = "abcdef";
\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix($ascii, \\strlen($ascii));
$uni = "héllo😀z";
\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix($uni, \\strlen($uni));
echo json_encode([
  \\Demo\\majDemo_takemajWrap(-2, $ascii),
  \\Demo\\majDemo_takemajWrap(0, $ascii),
  \\Demo\\majDemo_takemajWrap(3, $ascii),
  \\Demo\\majDemo_takemajWrap(99, $ascii),
  \\Demo\\majDemo_takemajWrap(3, $uni),
  \\Demo\\majDemo_takemajWrap(7, $uni),
]);
`);
  assert.deepEqual(JSON.parse(out), ['', '', 'abc', 'abcdef', 'hél', 'héllo😀']);
});

test('Wave 24B: TailInline admits Failed pattern match PhpRaw and eliminates param copy slots post-clean', () => {
  const leafCls = '\\Demo\\Demo_Leaf';
  const nodeCls = '\\Demo\\Demo_Node';
  const fpmThrow = new Ast.PhpThrow(
    new Ast.PhpRaw('"Failed pattern match at " . __FILE__ . ":" . __LINE__'),
  );

  const mkDecl = {
    identifier: 'Demo_mk',
    expression: new Ast.PhpUncurriedFunction(
      'Demo_mk',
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
                  new Ast.PhpNew(nodeCls, [
                    new Ast.PhpBinOp(
                      '+',
                      new Ast.PhpInt(1),
                      new Ast.PhpPropertyAccess(new Ast.PhpVar('l'), 'value0'),
                    ),
                    new Ast.PhpVar('k'),
                  ]),
                ),
              ],
              [],
            ),
            new Ast.PhpIf(
              new Ast.PhpInstanceOf(new Ast.PhpVar('r'), leafCls),
              [
                new Ast.PhpReturn(
                  new Ast.PhpNew(nodeCls, [new Ast.PhpInt(1), new Ast.PhpVar('k')]),
                ),
              ],
              [],
            ),
            fpmThrow,
          ],
          [],
        ),
        fpmThrow,
      ],
    ),
  };

  const balDecl = {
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
                new Ast.PhpReturn(
                  new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mk'), [
                    new Ast.PhpVar('k'),
                    new Ast.PhpVar('l'),
                    new Ast.PhpVar('r'),
                  ]),
                ),
              ],
              [],
            ),
            new Ast.PhpReturn(
              new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Demo']), 'mk'), [
                new Ast.PhpVar('k'),
                new Ast.PhpVar('l'),
                new Ast.PhpVar('r'),
              ]),
            ),
          ],
          [],
        ),
        fpmThrow,
      ],
    ),
  };

  const fam = setFromFoldable(foldableArray)(ordString)([leafCls, nodeCls]);
  const closedAdts = fromFoldable(ordString)(foldableArray)([
    new Tuple(leafCls, fam),
    new Tuple(nodeCls, fam),
  ]);

  const file = makeFile(['Demo'], [mkDecl, balDecl]);
  const postTail = TailInline.optimizePostClean(BranchClean.optimize(closedAdts)(file));
  const refined = BranchClean.optimize(closedAdts)(postTail);
  const php = printFile(refined);
  const balSection = php.slice(php.indexOf('// Demo_bal'));

  assert.doesNotMatch(
    balSection,
    /majDemo_mk/,
    'leaf helper with Failed pattern match PhpRaw is tail-inlined',
  );
  assert.doesNotMatch(
    balSection,
    /__phpurs_inline_/,
    'unassigned PhpVar params incur zero local copy slots',
  );
  assert.match(balSection, /new \\Demo\\Demo_Node\(\(1 \+ \(\$l\)->\{'value0'\}\), \$k\)/);

  const bodyOnly = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace\s+[^;]+;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/gm, '');
  const out = runRawPhp(`<?php
namespace Demo {
class Demo_Leaf { public static $instance; }
Demo_Leaf::$instance = new Demo_Leaf();
class Demo_Node { public function __construct(public $value0, public $value1) {} }
${bodyOnly}
$n = new Demo_Node(4, 10);
$r1 = majDemo_bal(99, $n, $n);
$r2 = majDemo_bal(77, $n, Demo_Leaf::$instance);
$threw = false;
try { majDemo_bal(1, $n, (object)[]); } catch (\\Exception $e) { $threw = str_contains($e->getMessage(), 'Failed pattern match'); }
echo json_encode([$r1->value0, $r1->value1, $r2->value0, $r2->value1, $threw]);
}
`);
  assert.deepEqual(JSON.parse(out), [5, 99, 1, 77, true]);
});

test('Wave 24C: Simplify.PartialHof specializes top-level HOFs and ArrayLoops.Unfold emits direct global call', () => {
  const incDef = abs([1], add(loc(1), lit(1)));
  const stepWithDef = abs(
    [2, 3, 4],
    new S.LetRec(
      5,
      [
        new Tuple(
          'go',
          abs(
            [6],
            branch(
              [
                [
                  isTag('Step', 'Demo', loc(6)),
                  app(loc(3), [
                    productField(loc(6), 'Step', 0, 'Demo'),
                    app(loc(2), [productField(loc(6), 'Step', 0, 'Demo')]),
                  ]),
                ],
                [isTag('Done', 'Demo', loc(6)), app(loc(4), [lit(0)])],
              ],
              fail('Failed pattern match'),
            ),
          ),
        ),
      ],
      loc(5),
    ),
  );
  const stepAscDef = app(v('stepWith', 'Demo'), [
    v('inc', 'Demo'),
    abs([10, 11], add(loc(10), loc(11))),
    abs([12], lit(7)),
  ]);
  const stepUnfDef = abs(
    [20],
    branch(
      [
        [
          gtInt(loc(20), lit(0)),
          ctor(
            'Just',
            'Data.Maybe',
            [ctor('Tuple', 'Data.Tuple', [loc(20), subInt(loc(20), lit(1))], 'Tuple')],
            'Maybe',
          ),
        ],
      ],
      ctor('Nothing', 'Data.Maybe', [], 'Maybe'),
    ),
  );
  const runUnfoldDef = abs(
    [25],
    app(v('unfoldrArrayImpl', 'Data.Unfoldable'), [
      v('isNothing', 'Data.Maybe'),
      v('fromJust', 'Data.Maybe'),
      v('fst', 'Data.Tuple'),
      v('snd', 'Data.Tuple'),
      v('stepUnf', 'Demo'),
      loc(25),
    ]),
  );

  const php = render(
    [
      nonRec('inc', incDef),
      nonRec('stepWith', stepWithDef),
      nonRec('stepAsc', stepAscDef),
      nonRec('stepUnf', stepUnfDef),
      nonRec('runUnfold', runUnfoldDef),
    ],
    {
      dataDecls: [
        {
          name: 'Iter',
          vars: [],
          constructors: [
            { name: 'Done', fields: [] },
            { name: 'Step', fields: [{}] },
          ],
        },
      ],
    },
  );

  assert.match(
    php,
    /function majDemo_stepmajAsc__phpurs_exact/,
    'PartialHof turns stepAsc into direct native function',
  );
  const stepAscSec = php.slice(
    php.indexOf('function majDemo_stepmajAsc__phpurs_exact'),
    php.indexOf('function majDemo_stepmajAsc('),
  );
  assert.doesNotMatch(stepAscSec, /stepWith/, 'stepAsc no longer calls stepWith');
  assert.match(stepAscSec, /majDemo_inc__phpurs_exact/, 'stepAsc calls inc directly');
  const unfoldSec = php.slice(
    php.indexOf('function majDemo_runmajUnfold__phpurs_exact'),
    php.indexOf('function majDemo_runmajUnfold('),
  );
  assert.doesNotMatch(
    unfoldSec,
    /__uf_fn_/,
    'Unfold omits closure temp for top-level global step function',
  );
  assert.match(
    unfoldSec,
    /majDemo_stepmajUnf__phpurs_exact/,
    'Unfold calls global step function directly',
  );

  runPhpWithStubs(
    php,
    `
$a = \\Demo\\majDemo_stepmajAsc__phpurs_exact(new \\Demo\\Demo_Step(10));
$b = \\Demo\\majDemo_stepmajAsc__phpurs_exact(\\Demo\\Demo_Done::$instance);
$c = \\Demo\\majDemo_runmajUnfold__phpurs_exact(3);
if ($a !== 21 || $b !== 7 || $c !== [3, 2, 1]) { exit(1); }
`,
    `
namespace Data\\Maybe {
  class Data_Maybe_Nothing { public static $instance; }
  Data_Maybe_Nothing::$instance = new Data_Maybe_Nothing();
  class Data_Maybe_Just { public function __construct(public $value0) {} }
}
namespace Data\\Tuple {
  class Data_Tuple_Tuple { public function __construct(public $value0, public $value1) {} }
}
`,
  );
});

test('Wave 24D: TcoTemps pure-prefix scheduling + SnocCow COW append + FoldScalar LetRec support', () => {
  const snocCall = (arr, elem) =>
    new Ast.PhpCall(new Ast.PhpGlobalVar(new Just(['Data', 'Array']), 'snoc'), [arr, elem]);

  const loopDecl = {
    identifier: 'Demo_splitPush',
    expression: new Ast.PhpNativeFunction(
      'Demo_splitPush',
      [
        { name: 'n', type_: '' },
        { name: 'cur', type_: '' },
        { name: 'acc', type_: '' },
      ],
      '',
      [
        new Ast.PhpLabel('tco_loop_Demo_splitPush'),
        new Ast.PhpIf(
          new Ast.PhpBinOp('<=', new Ast.PhpVar('n'), new Ast.PhpInt(0)),
          [new Ast.PhpReturn(snocCall(new Ast.PhpVar('acc'), new Ast.PhpVar('cur')))],
          [],
        ),
        new Ast.PhpAssign('__tco_0', new Ast.PhpBinOp('-', new Ast.PhpVar('n'), new Ast.PhpInt(1))),
        new Ast.PhpAssign('__tco_1', new Ast.PhpString('x')),
        new Ast.PhpAssign('__tco_2', snocCall(new Ast.PhpVar('acc'), new Ast.PhpVar('cur'))),
        new Ast.PhpAssign('n', new Ast.PhpVar('__tco_0')),
        new Ast.PhpAssign('cur', new Ast.PhpVar('__tco_1')),
        new Ast.PhpAssign('acc', new Ast.PhpVar('__tco_2')),
        new Ast.PhpGoto('tco_loop_Demo_splitPush'),
      ],
    ),
  };

  const selfReadDecl = {
    identifier: 'Demo_pushLen',
    expression: new Ast.PhpNativeFunction('Demo_pushLen', [{ name: 'xs', type_: '' }], '', [
      new Ast.PhpAssign(
        'xs',
        snocCall(new Ast.PhpVar('xs'), new Ast.PhpNamedCall('\\count', [new Ast.PhpVar('xs')])),
      ),
      new Ast.PhpReturn(new Ast.PhpVar('xs')),
    ]),
  };

  const refDecl = {
    identifier: 'Demo_refSkip',
    expression: new Ast.PhpPrivateFunction('Demo_refSkip', [{ name: 'xs', type_: '&' }], '', [
      new Ast.PhpAssign('xs', snocCall(new Ast.PhpVar('xs'), new Ast.PhpInt(1))),
      new Ast.PhpReturn(new Ast.PhpVar('xs')),
    ]),
  };

  const php = printFile(
    BranchClean.optimize(emptyMap)(makeFile(['Demo'], [loopDecl, selfReadDecl, refDecl])),
  );
  const splitSec = php.slice(php.indexOf('// Demo_splitPush'), php.indexOf('// Demo_pushLen'));
  assert.doesNotMatch(splitSec, /__tco_/, 'TcoTemps schedules pure-prefixed snoc without temps');
  assert.doesNotMatch(
    splitSec,
    /snoc/,
    'SnocCow lowers both TCO update and tail return to $acc[] = ...',
  );
  assert.match(splitSec, /\$acc\[\] = \$cur;/);
  const refSec = php.slice(php.indexOf('// Demo_refSkip'));
  assert.match(refSec, /snoc/, 'SnocCow refuses &-reference parameter');

  const bodyOnly = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace\s+[^;]+;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/gm, '');
  const out = runRawPhp(`<?php
namespace Data\\Array {
  function majData_majArray_snoc__phpurs_exact($a, $x) { $a[] = $x; return $a; }
  function majData_majArray_snoc($a, $x = null) { return majData_majArray_snoc__phpurs_exact($a, $x); }
  $GLOBALS['Data_Array_snoc'] = majData_majArray_snoc(...);
}
namespace Demo {
${bodyOnly}
$orig = ['init'];
$res = majDemo_splitmajPush(2, 'a', $orig);
$lenRes = majDemo_pushmajLen($orig);
echo json_encode([$orig, $res, $lenRes]);
}
`);
  assert.deepEqual(JSON.parse(out), [['init'], ['init', 'a', 'x', 'x'], ['init', 1]]);

  const foldExpr = abs(
    [1],
    app(v('foldlArray', 'Data.Foldable'), [
      abs(
        [2, 3],
        branch(
          [
            [
              new S.LetRec(
                4,
                [new Tuple('chk', abs([5], gtInt(loc(5), lit(100))))],
                app(loc(4), [prop(loc(2), 'sum')]),
              ),
              loc(2),
            ],
          ],
          rec([
            ['sum', add(prop(loc(2), 'sum'), loc(3))],
            ['out', app(v('snoc', 'Data.Array'), [prop(loc(2), 'out'), loc(3)])],
          ]),
        ),
      ),
      rec([
        ['sum', lit(0)],
        ['out', new S.Lit(new T.LitArray([]))],
      ]),
      loc(1),
    ]),
  );
  const foldPhp = render([nonRec('run', foldExpr)]);
  assert.match(foldPhp, /__al_fs_/, 'FoldScalar scalarizes record across non-capturing LetRec');
  assert.doesNotMatch(foldPhp, /snoc/, 'FoldScalar lowers snoc field update to COW push');
});

test('Wave 24E: Simplify.OrdDeforest drops redundant 3rd arm on total-order lex Ord and keeps Number NaN guard', () => {
  const mkLexCompare = (op1, op2) =>
    abs(
      [1, 2],
      new S.Let(
        new Just('c1'),
        3,
        ordImpl(op1, prop(loc(1), 'a'), prop(loc(2), 'a')),
        new S.Let(
          new Just('c2'),
          4,
          branch(
            [
              [
                isTag('EQ', 'Data.Ordering', loc(3)),
                ordImpl(op2, prop(loc(1), 'b'), prop(loc(2), 'b')),
              ],
            ],
            loc(3),
          ),
          branch(
            [
              [isTag('LT', 'Data.Ordering', loc(4)), lit(-1)],
              [isTag('GT', 'Data.Ordering', loc(4)), lit(1)],
              [isTag('EQ', 'Data.Ordering', loc(4)), lit(0)],
            ],
            fail('Failed pattern match'),
          ),
        ),
      ),
    );

  const php = render([
    nonRec('cmpTotal', mkLexCompare('ordIntImpl', 'ordStringImpl')),
    nonRec('cmpNum', mkLexCompare('ordNumberImpl', 'ordIntImpl')),
  ]);

  const totalSec = php.slice(
    php.indexOf('function majDemo_cmpmajTotal__phpurs_exact'),
    php.indexOf('function majDemo_cmpmajTotal('),
  );
  const numSec = php.slice(
    php.indexOf('function majDemo_cmpmajNum__phpurs_exact'),
    php.indexOf('function majDemo_cmpmajNum('),
  );
  assert.doesNotMatch(
    totalSec,
    /Failed pattern match/,
    'total-order lex Ord drops redundant 3rd arm and Fail',
  );
  assert.match(numSec, /Failed pattern match/, 'Number lex Ord retains 3rd arm for NaN safety');

  runPhpWithStubs(
    php,
    `
$a = (object)['a' => 1, 'b' => 'alpha'];
$b = (object)['a' => 1, 'b' => 'beta'];
$c = (object)['a' => 2, 'b' => 'alpha'];
if (\\Demo\\majDemo_cmpmajTotal__phpurs_exact($a, $b) !== -1) { exit(1); }
if (\\Demo\\majDemo_cmpmajTotal__phpurs_exact($c, $a) !== 1) { exit(1); }
if (\\Demo\\majDemo_cmpmajTotal__phpurs_exact($a, $a) !== 0) { exit(1); }
`,
    orderingStub,
  );
});
