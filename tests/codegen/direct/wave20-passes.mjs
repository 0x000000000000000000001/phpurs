// Generalized regression tests for Wave 20 passes:
// 1. ListFusion.ArrayRange (ascending fusion + descending rangeImpl fallback)
// 2. Simplify.Effects (transformer dict lowering) + Simplify.Hoist (Var-call inline,
//    branch-arm Ctor projection push, recursive uniform-Abs TCO arity float)
// 3. StringCursor.RegexCursor + phpurs-strings pcreG (ASCII fast-path, UTF-8 fallback,
//    unsafe regex refusals for ^a|b / \b / m-flag / lookbehind)
// 4. ArrayLoops.Unfold (unfoldrArrayImpl inline deforestation + dynamic fallback)
// 5. ArrayLoops.Traverse (traverseArrayImpl Maybe & Either inline + dynamic + fail-first)
// 6. PropPromote.LicmProps (0-trip safe read-only record hoisting)
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as PropPromote from '../../../output/Phpurs.PhpPass.PropPromote/index.js';
import * as RegexCursor from '../../../output/Phpurs.PhpPass.StringCursor.RegexCursor/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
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
  productCtor,
  productField,
  sumField,
  add,
  gtInt,
  gte,
  eqInt,
  modInt,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const regexPhpPath = path.resolve(
  __dirname,
  '../../../../phpurs-strings/src/Data/String/Regex.php',
);

const runRawPhp = (code) => {
  const res = spawnSync('php', ['-d', 'xdebug.mode=off', '-d', 'opcache.enable_cli=0'], {
    input: code,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

const justCtor = (x) => ctor('Just', 'Data.Maybe', [x], 'Maybe');
const nothingCtor = () => ctor('Nothing', 'Data.Maybe', [], 'Maybe');
const leftCtor = (x) => ctor('Left', 'Data.Either', [x], 'Either');
const rightCtor = (x) => ctor('Right', 'Data.Either', [x], 'Either');
const tupleCtor = (a, b) => productCtor('Tuple', 'Data.Tuple', [a, b], 'Tuple');
const tupleField = (e, idx) => productField(e, 'Tuple', idx, 'Data.Tuple');
const let_ = (lvl, val, body) => new S.Let(new Just('x' + lvl), lvl, val, body);
const branch = (pairs, def) =>
  new S.Branch(
    pairs.map(([c, b]) => new S.Pair(c, b)),
    def,
  );
const fail = (msg) => new S.Fail(msg);
const isTag = (tag, mod, e) =>
  new S.PrimOp(new S.Op1(new S.OpIsTag(new T.Qualified(new Just(mod), tag)), e));
const field = (e, tag, typeName, idx, mod) => sumField(e, tag, typeName, idx, mod);

test('ListFusion.ArrayRange: fuses ascending range+filter+fold and falls back on descending range', () => {
  const sumMod3 = new Tuple(
    'sumMod3',
    abs(
      [0, 1],
      app(v('foldlArray', 'Data.Foldable'), [
        v('intAdd', 'Data.Semiring'),
        lit(0),
        uapp(v('filterImpl', 'Data.Array'), [
          abs([2], eqInt(modInt(loc(2), lit(3)), lit(0))),
          uapp(v('rangeImpl', 'Data.Array'), [loc(0), loc(1)]),
        ]),
      ]),
    ),
  );
  const sumPlain = new Tuple(
    'sumPlain',
    abs(
      [0, 1],
      app(v('foldlArray', 'Data.Foldable'), [
        v('intAdd', 'Data.Semiring'),
        lit(10),
        uapp(v('rangeImpl', 'Data.Array'), [loc(0), loc(1)]),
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

test('Simplify.Effects & Hoist: transformer lowering, Tuple projection push, Var-call inline, rec Abs float', () => {
  const stateStep = new Tuple(
    'stateStep',
    abs(
      [0, 1],
      new S.EffectBind(
        new Just('x2'),
        2,
        branch(
          [
            [
              eqInt(modInt(loc(0), lit(2)), lit(0)),
              app(
                prop(
                  app(v('monadStateStateT', 'Control.Monad.State.Trans'), [
                    v('monadEffect', 'Effect'),
                  ]),
                  'state',
                ),
                [abs([3], tupleCtor(lit(0), add(loc(3), loc(0)))), loc(1)],
              ),
            ],
          ],
          new S.EffectPure(tupleCtor(lit(0), add(loc(1), lit(1)))),
        ),
        new S.EffectPure(tupleField(loc(2), 1)),
      ),
    ),
  );
  const recRun = new Tuple(
    'recRun',
    abs(
      [0, 1],
      branch(
        [[gte(loc(0), lit(5)), abs([2], loc(2))]],
        let_(
          3,
          uapp(v('indexImpl', 'Data.Array'), [
            v('Just', 'Data.Maybe'),
            v('Nothing', 'Data.Maybe'),
            loc(1),
            loc(0),
          ]),
          branch(
            [
              [
                isTag('Just', 'Data.Maybe', loc(3)),
                abs(
                  [4],
                  app(app(v('recRun', 'Demo'), [add(loc(0), lit(1)), loc(1)]), [
                    add(loc(4), field(loc(3), 'Just', 'Maybe', 0, 'Data.Maybe')),
                  ]),
                ),
              ],
              [isTag('Nothing', 'Data.Maybe', loc(3)), abs([5], loc(5))],
            ],
            fail('partial'),
          ),
        ),
      ),
    ),
  );
  const mkErr = new Tuple(
    'mkErr',
    abs([0], let_(1, v('Left', 'Data.Either'), app(loc(1), [loc(0)]))),
  );
  const php = render([
    { recursive: false, bindings: [stateStep] },
    { recursive: true, bindings: [recRun] },
    { recursive: false, bindings: [mkErr] },
  ]);
  assert.doesNotMatch(php, /monadStateStateT/, 'expected StateT dict call lowered');
  assert.doesNotMatch(php, /Data_Tuple_Tuple/, 'expected branch Tuple projection pushed');
  assert.match(php, /tco_loop_Demo_recRun/, 'expected recRun floated to 3-arg TCO loop');
  assert.match(php, /new \\Data\\Either\\Data_Either_Left\(/, 'expected Left var call inlined');

  runPhpWithStubs(
    php,
    `
    $GLOBALS['Data_Unit_unit'] = null;
    $got = [
      \\phpurs_execute_effect(\\Demo\\majDemo_statemajStep__phpurs_exact(4, 10)),
      \\phpurs_execute_effect(\\Demo\\majDemo_statemajStep__phpurs_exact(3, 10)),
      \\Demo\\majDemo_recmajRun__phpurs_exact(0, [2, 3, 5, 7, 11], 100),
      \\Demo\\majDemo_recmajRun__phpurs_exact(0, [2, 3], 100),
      (\\Demo\\majDemo_mkmajErr__phpurs_exact("boom"))->value0,
    ];
    if ($got !== [14, 11, 128, 105, 'boom']) { throw new \\Exception('mismatch: ' . json_encode($got)); }
    `,
  );
});

test('ArrayLoops.Unfold & Traverse: deforested inline loops, dynamic callbacks, and fail-first', () => {
  const fromJustInlined = abs(
    [9],
    branch(
      [[isTag('Just', 'Data.Maybe', loc(9)), field(loc(9), 'Just', 'Maybe', 0, 'Data.Maybe')]],
      fail('fromJust'),
    ),
  );
  const unfoldInline = new Tuple(
    'unfoldInline',
    abs(
      [0],
      app(v('unfoldrArrayImpl', 'Data.Unfoldable'), [
        v('isNothing', 'Data.Maybe'),
        fromJustInlined,
        v('fst', 'Data.Tuple'),
        v('snd', 'Data.Tuple'),
        abs(
          [1],
          branch(
            [[gtInt(loc(1), loc(0)), nothingCtor()]],
            justCtor(tupleCtor(loc(1), add(loc(1), lit(1)))),
          ),
        ),
        lit(1),
      ]),
    ),
  );
  const unfoldDyn = new Tuple(
    'unfoldDyn',
    abs(
      [0, 1],
      app(v('unfoldrArrayImpl', 'Data.Unfoldable'), [
        v('isNothing', 'Data.Maybe'),
        v('fromJust', 'Data.Maybe'),
        v('fst', 'Data.Tuple'),
        v('snd', 'Data.Tuple'),
        loc(0),
        loc(1),
      ]),
    ),
  );
  const maybeMap = abs(
    [20, 21],
    branch(
      [
        [
          isTag('Just', 'Data.Maybe', loc(21)),
          justCtor(app(loc(20), [field(loc(21), 'Just', 'Maybe', 0, 'Data.Maybe')])),
        ],
      ],
      nothingCtor(),
    ),
  );
  const maybeApply = abs(
    [22, 23],
    branch(
      [
        [
          isTag('Just', 'Data.Maybe', loc(22)),
          branch(
            [
              [
                isTag('Just', 'Data.Maybe', loc(23)),
                justCtor(
                  app(field(loc(22), 'Just', 'Maybe', 0, 'Data.Maybe'), [
                    field(loc(23), 'Just', 'Maybe', 0, 'Data.Maybe'),
                  ]),
                ),
              ],
            ],
            nothingCtor(),
          ),
        ],
        [isTag('Nothing', 'Data.Maybe', loc(22)), loc(22)],
      ],
      fail('apply'),
    ),
  );
  const travMaybe = new Tuple(
    'travMaybe',
    abs(
      [0, 1],
      app(v('traverseArrayImpl', 'Data.Traversable'), [
        maybeApply,
        maybeMap,
        v('Just', 'Data.Maybe'),
        abs([2], branch([[eqInt(loc(2), loc(0)), nothingCtor()]], justCtor(add(loc(2), lit(1))))),
        loc(1),
      ]),
    ),
  );
  const travEither = new Tuple(
    'travEither',
    abs(
      [0, 1],
      app(v('traverseArrayImpl', 'Data.Traversable'), [
        prop(v('applyEither', 'Data.Either'), 'apply'),
        prop(v('functorEither', 'Data.Either'), 'map'),
        v('Right', 'Data.Either'),
        abs(
          [2],
          branch([[gtInt(loc(2), loc(0)), leftCtor(loc(2))]], rightCtor(add(loc(2), lit(10)))),
        ),
        loc(1),
      ]),
    ),
  );
  const php = render([
    { recursive: false, bindings: [unfoldInline] },
    { recursive: false, bindings: [unfoldDyn] },
    { recursive: false, bindings: [travMaybe] },
    { recursive: false, bindings: [travEither] },
  ]);
  assert.doesNotMatch(php, /unfoldrmajArraymajImpl/, 'expected unfoldrArrayImpl lowered');
  assert.doesNotMatch(php, /traversemajArraymajImpl/, 'expected traverseArrayImpl lowered');

  runPhpWithStubs(
    php,
    `
    $dynStep = fn($n) => $n <= 0 ? \\Data\\Maybe\\Data_Maybe_Nothing::$instance : new \\Data\\Maybe\\Data_Maybe_Just(new \\Data\\Tuple\\Data_Tuple_Tuple($n * 10, $n - 1));
    $mOk = \\Demo\\majDemo_travmajMaybe__phpurs_exact(99, [1, 2, 3]);
    $mFail = \\Demo\\majDemo_travmajMaybe__phpurs_exact(1, [1, 2, 3]);
    $eOk = \\Demo\\majDemo_travmajEither__phpurs_exact(10, [1, 2, 3]);
    $eFail = \\Demo\\majDemo_travmajEither__phpurs_exact(2, [1, 5, 9]);
    $got = [
      \\Demo\\majDemo_unfoldmajInline__phpurs_exact(4),
      \\Demo\\majDemo_unfoldmajInline__phpurs_exact(0),
      \\Demo\\majDemo_unfoldmajDyn__phpurs_exact($dynStep, 3),
      $mOk instanceof \\Data\\Maybe\\Data_Maybe_Just ? $mOk->value0 : null,
      $mFail instanceof \\Data\\Maybe\\Data_Maybe_Nothing,
      $eOk instanceof \\Data\\Either\\Data_Either_Right ? $eOk->value0 : null,
      $eFail instanceof \\Data\\Either\\Data_Either_Left ? $eFail->value0 : null,
    ];
    if ($got !== [[1, 2, 3, 4], [], [30, 20, 10], [2, 3, 4], true, [11, 12, 13], 5]) {
      throw new \\Exception('mismatch: ' . json_encode($got));
    }
    `,
  );
});

test('StringCursor.RegexCursor & pcreG: ASCII cursor, UTF-8 fallback, and unsafe regex refusals', () => {
  const justCls = '\\Data\\Maybe\\Data_Maybe_Just';
  const nothingCls = '\\Data\\Maybe\\Data_Maybe_Nothing';
  const body = [
    new Ast.PhpLabel('tco_loop_tok'),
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
      new Ast.PhpInstanceOf(new Ast.PhpVar('m'), justCls),
      [
        new Ast.PhpAssign(
          'g0',
          new Ast.PhpArrayIndex(
            new Ast.PhpPropertyAccess(new Ast.PhpVar('m'), 'value0'),
            new Ast.PhpInt(0),
          ),
        ),
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('g0'), justCls),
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
                new Ast.PhpGoto('tco_loop_tok'),
              ],
              [],
            ),
            new Ast.PhpReturn(new Ast.PhpVar('acc')),
          ],
          [],
        ),
        new Ast.PhpIf(
          new Ast.PhpInstanceOf(new Ast.PhpVar('g0'), nothingCls),
          [new Ast.PhpReturn(new Ast.PhpVar('acc'))],
          [],
        ),
        new Ast.PhpThrow(new Ast.PhpString('fail')),
      ],
      [],
    ),
    new Ast.PhpIf(
      new Ast.PhpInstanceOf(new Ast.PhpVar('m'), nothingCls),
      [new Ast.PhpReturn(new Ast.PhpVar('acc'))],
      [],
    ),
    new Ast.PhpThrow(new Ast.PhpString('fail')),
  ];
  const file = {
    namespace: ['RcTest'],
    rawDecls: [],
    decls: [
      {
        identifier: 'RcTest_tok',
        expression: new Ast.PhpNativeFunction(
          'RcTest_tok',
          [
            { name: 're', type_: '' },
            { name: 'rem', type_: '' },
            { name: 'acc', type_: '' },
          ],
          'int',
          body,
        ),
      },
    ],
    imports: [],
    arities: emptyMap,
  };
  const opt = RegexCursor.optimize(file);
  const php = printPhpFile(false)('')(emptyMap)(opt);
  assert.match(php, /\\preg_match\(\$__rc_pcre/, 'expected RegexCursor fast path');
  assert.match(php, /isset\(\(\$re\)->\{'pcreG'\}\)/, 'expected pcreG guard');

  const regexPhp = readFileSync(regexPhpPath, 'utf8')
    .replace(/^<\?php\s*/, '')
    .replace(/\breturn\s+\$exports\s*;/, '');
  const cleanMod = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace RcTest;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/m, '');
  const driver = `<?php
namespace Data\\Maybe {
  final class Data_Maybe_Just { public function __construct(public $value0) {} }
  final class Data_Maybe_Nothing { public static $instance; }
  Data_Maybe_Nothing::$instance = new Data_Maybe_Nothing();
  $GLOBALS['Data_Maybe_Just'] = fn($x) => new Data_Maybe_Just($x);
}
namespace Data\\String\\CodeUnits {
  function phpurs_cu_is_ascii_prefix(string $s, int $len): bool { return \\strspn($s, implode('', array_map('chr', range(0, 127)))) === $len; }
  function phpurs_cu_length(string $s): int { return \\strlen(\\mb_convert_encoding($s, 'UTF-16LE', 'UTF-8')) >> 1; }
  function phpurs_cu_drop(string $s, int $n): string {
    $u = \\mb_convert_encoding($s, 'UTF-16LE', 'UTF-8');
    return \\mb_convert_encoding(\\substr($u, $n * 2), 'UTF-8', 'UTF-16LE');
  }
}
namespace Data\\String\\Regex {
  $exports = [];
  ${regexPhp}
  $GLOBALS['__regexImpl'] = $exports['regexImpl'];
  function phpurs_regex_match($r, $s) {
    if (\\preg_match($r->pcre, $s, $m, \\PREG_UNMATCHED_AS_NULL)) {
      $res = [];
      foreach ($m as $v) { $res[] = $v === null ? \\Data\\Maybe\\Data_Maybe_Nothing::$instance : new \\Data\\Maybe\\Data_Maybe_Just($v); }
      return new \\Data\\Maybe\\Data_Maybe_Just($res);
    }
    return \\Data\\Maybe\\Data_Maybe_Nothing::$instance;
  }
}
namespace RcTest {
  ${cleanMod}
}
namespace {
  $mkRe = $GLOBALS['__regexImpl'](fn($e) => ['err', $e], fn($r) => $r);
  $reSafe = $mkRe('^([a-z]+|[0-9]+| +)', '');
  $reAlt = $mkRe('^a|b', '');
  $reBound = $mkRe('^\\bfoo', '');
  $reMulti = $mkRe('^foo', 'm');
  $reLook = $mkRe('^(?<=x)a', '');
  $reUni = $mkRe('^([\\p{L}]+|[0-9]+| +)', 'u');
  echo json_encode([
    isset($reSafe->pcreG),
    isset($reAlt->pcreG),
    isset($reBound->pcreG),
    isset($reMulti->pcreG),
    isset($reLook->pcreG),
    isset($reUni->pcreG),
    \\RcTest\\majRcmajTest_tok($reSafe, 'abc 123 def', 0),
    \\RcTest\\majRcmajTest_tok($reUni, 'αβ 12 γδ', 0),
    \\RcTest\\majRcmajTest_tok($reAlt, 'ab', 0),
  ]);
}
`;
  const out = runRawPhp(driver);
  assert.equal(out, JSON.stringify([true, false, false, false, false, true, 11, 8, 2]));
});

test('PropPromote.LicmProps: hoists read-only record accesses safely with 0-trip guard', () => {
  const whileBody = [
    new Ast.PhpAssign('acc', new Ast.PhpInt(0)),
    new Ast.PhpAssign('i', new Ast.PhpInt(0)),
    new Ast.PhpWhile(new Ast.PhpBinOp('<', new Ast.PhpVar('i'), new Ast.PhpVar('n')), [
      new Ast.PhpAssign(
        'acc',
        new Ast.PhpBinOp(
          '+',
          new Ast.PhpVar('acc'),
          new Ast.PhpRecordAccess(new Ast.PhpVar('cfg'), 'step'),
        ),
      ),
      new Ast.PhpAssign('i', new Ast.PhpBinOp('+', new Ast.PhpVar('i'), new Ast.PhpInt(1))),
    ]),
    new Ast.PhpReturn(new Ast.PhpVar('acc')),
  ];
  const file = {
    namespace: ['LpTest'],
    rawDecls: [],
    decls: [
      {
        identifier: 'LpTest_run',
        expression: new Ast.PhpNativeFunction(
          'LpTest_run',
          [
            { name: 'cfg', type_: '' },
            { name: 'n', type_: '' },
          ],
          'int',
          whileBody,
        ),
      },
    ],
    imports: [],
    arities: emptyMap,
  };
  const opt = PropPromote.optimize(file);
  const php = printPhpFile(false)('')(emptyMap)(opt);
  assert.match(php, /\$__lp_cfg_step = \(\$cfg\)->\{'step'\}/, 'expected read-only prop hoisted');

  const cleanMod = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace LpTest;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/m, '');
  const out = runRawPhp(`<?php
${withRuntime('').replace(/^<\?php\s*/, '')}
${cleanMod}
echo json_encode([
  majLpmajTest_run((object)['step' => 7], 5),
  majLpmajTest_run(null, 0),
]);
`);
  assert.equal(out, JSON.stringify([35, 0]));
});
