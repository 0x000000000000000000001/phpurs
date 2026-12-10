// Generalized regression tests for Wave 21 passes:
// 1. BranchClean.AdtDispatch: >=4-arm switch($v::class) with non-object/untyped fallback,
//    3-tier hot-arm ordering, and total-order trichotomy folding (refusing floats)
// 2. PropPromote.LicmProps.peelLicmInits: 0-trip laziness preservation + TCO temp cleanup
// 3. CodeUnits.singleton identity & StringCursor.AsciiIndex (mid-body TCO label, control-flow
//    prefix guard, slice/length rewrite, UTF-8 fallback)
// 4. Simplify.OrdDeforest: 2-level lexicographical Ordering deforestation
// 5. ArrayLoops.Eq, ArrayLoops.Fold (\array_sum), and Simplify.Compose pure combinator eta
// 6. phpurs-strings ASCII fast-paths (toLower/toUpper, _toCodePointArray) + Unicode parity
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import * as PropPromote from '../../../output/Phpurs.PhpPass.PropPromote/index.js';
import * as StringCursor from '../../../output/Phpurs.PhpPass.StringCursor/index.js';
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
  litNum,
  app,
  uapp,
  abs,
  prop,
  ctor,
  add,
  eqInt,
  isTag,
  render,
  runPhpWithStubs,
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

const let_ = (lvl, val, body) => new S.Let(new Just('x' + lvl), lvl, val, body);
const branch = (pairs, def) =>
  new S.Branch(
    pairs.map(([c, b]) => new S.Pair(c, b)),
    def,
  );
const fail = (msg) => new S.Fail(msg);
const ordCtor = (name) => ctor(name, 'Data.Ordering', [], 'Ordering');
const addNum = (a, b) => new S.PrimOp(new S.Op2(new S.OpNumberNum(S.OpAdd.value), a, b));

test('BranchClean.AdtDispatch: >=4-arm switch($v::class), 3-tier hot-arm order, and trichotomy fold', () => {
  const mkArm = (cls, ret) =>
    new Ast.PhpIf(new Ast.PhpInstanceOf(new Ast.PhpVar('x'), cls), [new Ast.PhpReturn(ret)], []);
  const switchBody = [
    mkArm('\\Demo\\C0', new Ast.PhpInt(10)),
    mkArm('\\Demo\\C1', new Ast.PhpInt(20)),
    mkArm('\\Demo\\C2', new Ast.PhpInt(30)),
    mkArm('\\Demo\\C3', new Ast.PhpInt(40)),
    new Ast.PhpThrow(new Ast.PhpString('Failed pattern match')),
  ];
  const hotOrderBody = [
    new Ast.PhpIf(
      new Ast.PhpInstanceOf(new Ast.PhpVar('t'), '\\Demo\\Leaf'),
      [new Ast.PhpReturn(new Ast.PhpInt(0))],
      [],
    ),
    new Ast.PhpIf(
      new Ast.PhpInstanceOf(new Ast.PhpVar('t'), '\\Demo\\Node'),
      [new Ast.PhpReturn(new Ast.PhpPropertyAccess(new Ast.PhpVar('t'), 'value0'))],
      [],
    ),
    new Ast.PhpThrow(new Ast.PhpString('Failed pattern match')),
  ];
  const triIntBody = [
    new Ast.PhpAssign('__t0', Ast.PhpNull.value),
    new Ast.PhpIf(
      new Ast.PhpBinOp('<', new Ast.PhpVar('a'), new Ast.PhpInt(0)),
      [new Ast.PhpAssign('__t0', new Ast.PhpInt(0)), new Ast.PhpGoto('end_tri')],
      [],
    ),
    new Ast.PhpIf(
      new Ast.PhpBinOp('===', new Ast.PhpVar('a'), new Ast.PhpInt(0)),
      [new Ast.PhpAssign('__t0', new Ast.PhpInt(0)), new Ast.PhpGoto('end_tri')],
      [],
    ),
    new Ast.PhpIf(
      new Ast.PhpBinOp('>', new Ast.PhpVar('a'), new Ast.PhpInt(0)),
      [new Ast.PhpAssign('__t0', new Ast.PhpVar('a')), new Ast.PhpGoto('end_tri')],
      [],
    ),
    new Ast.PhpThrow(new Ast.PhpString('Failed pattern match')),
    new Ast.PhpLabel('end_tri'),
    new Ast.PhpReturn(new Ast.PhpVar('__t0')),
  ];
  const triFloatBody = [
    new Ast.PhpAssign('__t1', Ast.PhpNull.value),
    new Ast.PhpIf(
      new Ast.PhpBinOp('<', new Ast.PhpVar('a'), new Ast.PhpNumber(0.0)),
      [new Ast.PhpAssign('__t1', new Ast.PhpInt(0)), new Ast.PhpGoto('end_trif')],
      [],
    ),
    new Ast.PhpIf(
      new Ast.PhpBinOp('===', new Ast.PhpVar('a'), new Ast.PhpNumber(0.0)),
      [new Ast.PhpAssign('__t1', new Ast.PhpInt(0)), new Ast.PhpGoto('end_trif')],
      [],
    ),
    new Ast.PhpIf(
      new Ast.PhpBinOp('>', new Ast.PhpVar('a'), new Ast.PhpNumber(0.0)),
      [new Ast.PhpAssign('__t1', new Ast.PhpInt(1)), new Ast.PhpGoto('end_trif')],
      [],
    ),
    new Ast.PhpThrow(new Ast.PhpString('Failed pattern match')),
    new Ast.PhpLabel('end_trif'),
    new Ast.PhpReturn(new Ast.PhpVar('__t1')),
  ];
  const file = {
    namespace: ['Demo'],
    rawDecls: [],
    decls: [
      {
        identifier: 'Demo_sw',
        expression: new Ast.PhpNativeFunction(
          'Demo_sw',
          [{ name: 'x', type_: '' }],
          '',
          switchBody,
        ),
      },
      {
        identifier: 'Demo_hot',
        expression: new Ast.PhpNativeFunction(
          'Demo_hot',
          [{ name: 't', type_: '' }],
          '',
          hotOrderBody,
        ),
      },
      {
        identifier: 'Demo_triInt',
        expression: new Ast.PhpNativeFunction(
          'Demo_triInt',
          [{ name: 'a', type_: 'int' }],
          'int',
          triIntBody,
        ),
      },
      {
        identifier: 'Demo_triFloat',
        expression: new Ast.PhpNativeFunction(
          'Demo_triFloat',
          [{ name: 'a', type_: 'float' }],
          'int',
          triFloatBody,
        ),
      },
    ],
    imports: [],
    arities: emptyMap,
  };
  const treeFamily = setFromFoldable(foldableArray)(ordString)(['\\Demo\\Leaf', '\\Demo\\Node']);
  const closedAdts = fromFoldable(ordString)(foldableArray)([
    new Tuple('\\Demo\\Leaf', treeFamily),
    new Tuple('\\Demo\\Node', treeFamily),
  ]);
  const opt = BranchClean.optimize(closedAdts)(file);
  const php = printPhpFile(false)('')(emptyMap)(opt);
  assert.match(php, /switch \(\$x::class\)/, 'expected >=4-arm switch($x::class)');
  assert.match(php, /\\is_object\(\$x\)/, 'expected is_object guard before switch($x::class)');
  const nodePos = php.indexOf('instanceof \\Demo\\Node');
  const leafPos = php.indexOf('instanceof \\Demo\\Leaf');
  assert.ok(nodePos > 0 && leafPos > nodePos, 'expected Node checked before Leaf');
  assert.match(
    php,
    /majDemo_trimajInt[\s\S]*?>[\s\S]*?\? \$a : 0/,
    'expected Int trichotomy folded',
  );
  assert.match(
    php,
    /majDemo_trimajFloat[\s\S]*?throw new \\Exception\("Failed pattern match"\)/,
    'expected Float trichotomy preserved for NaN safety',
  );

  const cleanMod = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace Demo;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/m, '');
  const out = runRawPhp(`<?php
namespace Demo {
  final class C0 {}
  final class C1 {}
  final class C2 {}
  final class C3 {}
  final class Other {}
  final class Leaf {}
  final class Node { public function __construct(public $value0) {} }
  ${cleanMod}
}
namespace {
  $caughtNull = false;
  try { \\Demo\\majDemo_sw(null); } catch (\\Exception $e) { $caughtNull = $e->getMessage() === 'Failed pattern match'; }
  $caughtOther = false;
  try { \\Demo\\majDemo_sw(new \\Demo\\Other()); } catch (\\Exception $e) { $caughtOther = $e->getMessage() === 'Failed pattern match'; }
  $caughtNan = false;
  try { \\Demo\\majDemo_trimajFloat(NAN); } catch (\\Exception $e) { $caughtNan = $e->getMessage() === 'Failed pattern match'; }
  echo json_encode([
    \\Demo\\majDemo_sw(new \\Demo\\C0()),
    \\Demo\\majDemo_sw(new \\Demo\\C3()),
    $caughtNull,
    $caughtOther,
    \\Demo\\majDemo_hot(new \\Demo\\Node(77)),
    \\Demo\\majDemo_hot(new \\Demo\\Leaf()),
    \\Demo\\majDemo_trimajInt(-5),
    \\Demo\\majDemo_trimajInt(0),
    \\Demo\\majDemo_trimajInt(12),
    $caughtNan,
  ]);
}
`);
  assert.equal(out, JSON.stringify([10, 40, true, true, 77, 0, 0, 0, 12, true]));
});

test('PropPromote.LicmProps.peelLicmInits: preserves 0-trip laziness and peels one-time init out of TCO loop', () => {
  const body = [
    new Ast.PhpAssign('__phpurs_licm_0', Ast.PhpNull.value),
    new Ast.PhpAssign('__phpurs_licm_0_init', new Ast.PhpBoolean(false)),
    new Ast.PhpLabel('tco_loop_Demo_go'),
    new Ast.PhpIf(
      new Ast.PhpBinOp('<=', new Ast.PhpVar('n'), new Ast.PhpInt(0)),
      [new Ast.PhpReturn(new Ast.PhpVar('acc'))],
      [],
    ),
    new Ast.PhpIf(
      new Ast.PhpUnaryOp('!', new Ast.PhpVar('__phpurs_licm_0_init')),
      [
        new Ast.PhpAssign('__phpurs_licm_0', new Ast.PhpCall(new Ast.PhpVar('mkStep'), [])),
        new Ast.PhpAssign('__phpurs_licm_0_init', new Ast.PhpBoolean(true)),
      ],
      [],
    ),
    new Ast.PhpAssign('__tco_n', new Ast.PhpBinOp('-', new Ast.PhpVar('n'), new Ast.PhpInt(1))),
    new Ast.PhpAssign(
      '__tco_acc',
      new Ast.PhpBinOp('+', new Ast.PhpVar('acc'), new Ast.PhpVar('__phpurs_licm_0')),
    ),
    new Ast.PhpAssign('n', new Ast.PhpVar('__tco_n')),
    new Ast.PhpAssign('acc', new Ast.PhpVar('__tco_acc')),
    new Ast.PhpGoto('tco_loop_Demo_go'),
  ];
  const file = {
    namespace: ['PeelTest'],
    rawDecls: [],
    decls: [
      {
        identifier: 'PeelTest_go',
        expression: new Ast.PhpNativeFunction(
          'PeelTest_go',
          [
            { name: 'mkStep', type_: '' },
            { name: 'n', type_: 'int' },
            { name: 'acc', type_: 'int' },
          ],
          'int',
          body,
        ),
      },
    ],
    imports: [],
    arities: emptyMap,
  };
  const opt = PropPromote.optimize(file);
  const php = printPhpFile(false)('')(emptyMap)(opt);
  assert.doesNotMatch(
    php,
    /__phpurs_licm_0_init/,
    'expected licm init flag eliminated after peeling',
  );

  const cleanMod = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace PeelTest;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/m, '');
  const out = runRawPhp(`<?php
${withRuntime('').replace(/^<\?php\s*/, '')}
${cleanMod}
$calls = 0;
$mk = function() use (&$calls) { $calls++; return 7; };
$r0 = majPeelmajTest_go($mk, 0, 100);
$c0 = $calls;
$r5 = majPeelmajTest_go($mk, 5, 10);
$c5 = $calls;
echo json_encode([$r0, $c0, $r5, $c5]);
`);
  assert.equal(out, JSON.stringify([100, 0, 45, 1]));
});

test('CodeUnits.singleton identity & StringCursor.AsciiIndex: mid-body TCO label, control-flow prefix, UTF-8 fallback', () => {
  const singleFn = new Tuple(
    'single',
    abs([0], app(v('singleton', 'Data.String.CodeUnits'), [loc(0)])),
  );
  const phpSingle = render([{ recursive: false, bindings: [singleFn] }]);
  assert.doesNotMatch(phpSingle, /singleton/, 'expected CodeUnits.singleton lowered to identity');

  const loopBody = [
    new Ast.PhpIf(
      new Ast.PhpBinOp('<=', new Ast.PhpVar('lim'), new Ast.PhpInt(0)),
      [new Ast.PhpReturn(new Ast.PhpString(''))],
      [],
    ),
    new Ast.PhpAssign('i', new Ast.PhpInt(0)),
    new Ast.PhpAssign('out', new Ast.PhpString('')),
    new Ast.PhpLabel('tco_loop_scan'),
    new Ast.PhpIf(
      new Ast.PhpBinOp(
        '>=',
        new Ast.PhpVar('i'),
        new Ast.PhpNamedCall('\\Data\\String\\CodeUnits\\phpurs_cu_length', [new Ast.PhpVar('s')]),
      ),
      [new Ast.PhpReturn(new Ast.PhpVar('out'))],
      [],
    ),
    new Ast.PhpAssign(
      'ch',
      new Ast.PhpNamedCall('\\Data\\String\\CodeUnits\\phpurs_cu_char_at', [
        new Ast.PhpVar('s'),
        new Ast.PhpVar('i'),
      ]),
    ),
    new Ast.PhpAssign('out', new Ast.PhpBinOp('.', new Ast.PhpVar('out'), new Ast.PhpVar('ch'))),
    new Ast.PhpAssign('i', new Ast.PhpBinOp('+', new Ast.PhpVar('i'), new Ast.PhpInt(1))),
    new Ast.PhpGoto('tco_loop_scan'),
  ];
  const file = {
    namespace: ['AscTest'],
    rawDecls: [],
    decls: [
      {
        identifier: 'AscTest_scan',
        expression: new Ast.PhpNativeFunction(
          'AscTest_scan',
          [
            { name: 's', type_: 'string' },
            { name: 'lim', type_: 'int' },
          ],
          'string',
          loopBody,
        ),
      },
    ],
    imports: [],
    arities: emptyMap,
  };
  const opt = StringCursor.optimize(file);
  const php = printPhpFile(false)('')(emptyMap)(opt);
  assert.match(php, /\$__cu_asc_s/, 'expected AsciiIndex hoisted for mid-body tco_loop_*');
  assert.ok(
    php.indexOf('if (($lim <= 0))') < php.indexOf('$__cu_len_s ='),
    'expected init placed after control-flow prefix early exit',
  );
  const cleanMod = php
    .replace(/^<\?php\s*/, '')
    .replace(/^namespace AscTest;\s*/m, '')
    .replace(/^if \(!\\function_exists.*$/m, '');
  const out = runRawPhp(`<?php
namespace Data\\String\\CodeUnits {
  function phpurs_cu_is_ascii_prefix(string $s, int $len): bool { return \\strspn($s, implode('', array_map('chr', range(0, 127)))) === $len; }
  function phpurs_cu_length(string $s): int { return \\strlen(\\mb_convert_encoding($s, 'UTF-16LE', 'UTF-8')) >> 1; }
  function phpurs_cu_char_at(string $s, int $i): ?string {
    $u = \\mb_convert_encoding($s, 'UTF-16LE', 'UTF-8');
    $n = \\strlen($u) >> 1;
    if ($i < 0 || $i >= $n) return null;
    return \\mb_convert_encoding(\\substr($u, $i * 2, 2), 'UTF-8', 'UTF-16LE');
  }
}
namespace AscTest {
  ${cleanMod}
}
namespace {
  echo json_encode([
    \\AscTest\\majAscmajTest_scan('hello', 0),
    \\AscTest\\majAscmajTest_scan('hello', 5),
    \\AscTest\\majAscmajTest_scan('éàü', 5),
  ]);
}
`);
  assert.deepEqual(JSON.parse(out), ['', 'hello', 'éàü']);
});

test('Simplify.OrdDeforest: 2-level lexicographical Ordering deforestation', () => {
  const cmpIntExpr = (a, b) =>
    uapp(v('ordIntImpl', 'Data.Ord'), [ordCtor('LT'), ordCtor('EQ'), ordCtor('GT'), a, b]);
  const lexLt = new Tuple(
    'lexLt',
    abs(
      [0, 1, 2, 3],
      let_(
        4,
        cmpIntExpr(loc(0), loc(2)),
        let_(
          5,
          branch([[isTag('EQ', 'Data.Ordering', loc(4)), cmpIntExpr(loc(1), loc(3))]], loc(4)),
          branch(
            [[isTag('LT', 'Data.Ordering', loc(5)), new S.Lit(new T.LitBoolean(true))]],
            new S.Lit(new T.LitBoolean(false)),
          ),
        ),
      ),
    ),
  );
  const php = render([{ recursive: false, bindings: [lexLt] }]);
  assert.doesNotMatch(php, /Data_Ordering_/, 'expected 2-level lex Ordering completely deforested');
  runPhpWithStubs(
    php,
    `
    $got = [
      \\Demo\\majDemo_lexmajLt__phpurs_exact(1, 9, 2, 0),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 0, 1, 9),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 3, 2, 5),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 5, 2, 5),
      \\Demo\\majDemo_lexmajLt__phpurs_exact(2, 7, 2, 5),
    ];
    if ($got !== [true, false, true, false, false]) { throw new \\Exception('mismatch: ' . json_encode($got)); }
    `,
  );
});

test('ArrayLoops.Eq, ArrayLoops.Fold (\\array_sum), and Simplify.Compose pure combinator eta', () => {
  const eqInts = new Tuple(
    'eqInts',
    abs(
      [0, 1],
      app(prop(app(v('eqArray', 'Data.Eq'), [v('eqInt', 'Data.Eq')]), 'eq'), [loc(0), loc(1)]),
    ),
  );
  const eqCustom = new Tuple(
    'eqCustom',
    abs([0, 1, 2], app(prop(app(v('eqArray', 'Data.Eq'), [loc(0)]), 'eq'), [loc(1), loc(2)])),
  );
  const eqImplFn = new Tuple(
    'eqImplFn',
    abs(
      [0, 1],
      app(v('eqArrayImpl', 'Data.Eq'), [abs([2, 3], eqInt(loc(2), loc(3))), loc(0), loc(1)]),
    ),
  );
  const sumComposed = new Tuple(
    'sumComposed',
    app(v('composeImpl', 'Control.Semigroupoid'), [
      app(v('foldlArray', 'Data.Foldable'), [abs([0, 1], add(loc(0), loc(1))), lit(0)]),
      v('mkArr', 'Demo'),
    ]),
  );
  const sumWithInit = new Tuple(
    'sumWithInit',
    abs(
      [0, 1],
      app(v('foldlArray', 'Data.Foldable'), [abs([2, 3], add(loc(2), loc(3))), loc(0), loc(1)]),
    ),
  );
  const sumFloats = new Tuple(
    'sumFloats',
    abs(
      [0],
      app(v('foldlArray', 'Data.Foldable'), [
        abs([1, 2], addNum(loc(1), loc(2))),
        litNum(0.0),
        loc(0),
      ]),
    ),
  );
  const sumFoldr = new Tuple(
    'sumFoldr',
    abs(
      [0],
      app(v('foldrArray', 'Data.Foldable'), [abs([1, 2], add(loc(1), loc(2))), lit(5), loc(0)]),
    ),
  );
  const mkArr = new Tuple('mkArr', abs([0], loc(0)));

  const php = render([
    { recursive: false, bindings: [mkArr] },
    { recursive: false, bindings: [eqInts] },
    { recursive: false, bindings: [eqCustom] },
    { recursive: false, bindings: [eqImplFn] },
    { recursive: false, bindings: [sumComposed] },
    { recursive: false, bindings: [sumWithInit] },
    { recursive: false, bindings: [sumFloats] },
    { recursive: false, bindings: [sumFoldr] },
  ]);
  assert.doesNotMatch(php, /Data_Eq_eqArray/, 'expected eqArray & eqArrayImpl lowered inline');
  assert.match(
    php,
    /function majDemo_summajComposed__phpurs_exact\(/,
    'expected compose(foldlArray) eta-expanded to direct fn',
  );
  assert.match(php, /\\array_sum\(/, 'expected Int/Number sum lowered to \\array_sum');

  runPhpWithStubs(
    php,
    `
    $dict = (object)['eq' => fn($a, $b) => strtolower($a) === strtolower($b)];
    $got = [
      \\Demo\\majDemo_eqmajInts__phpurs_exact([1, 2, 3], [1, 2, 3]),
      \\Demo\\majDemo_eqmajInts__phpurs_exact([1, 2, 3], [1, 2, 4]),
      \\Demo\\majDemo_eqmajInts__phpurs_exact([1, 2], [1, 2, 3]),
      \\Demo\\majDemo_eqmajCustom__phpurs_exact($dict, ['Ab', 'Cd'], ['ab', 'CD']),
      \\Demo\\majDemo_eqmajCustom__phpurs_exact($dict, ['Ab', 'Cd'], ['ab', 'XX']),
      \\Demo\\majDemo_eqmajCustom__phpurs_exact($dict, ['Ab'], ['ab', 'CD']),
      \\Demo\\majDemo_eqmajImplmajFn__phpurs_exact([4, 5], [4, 5]),
      \\Demo\\majDemo_eqmajImplmajFn__phpurs_exact([4, 5], [4, 6]),
      \\Demo\\majDemo_summajComposed__phpurs_exact([10, 20, 30]),
      \\Demo\\majDemo_summajComposed__phpurs_exact([]),
      \\Demo\\majDemo_summajWithmajInit__phpurs_exact(7, [1, 2, 3]),
      \\Demo\\majDemo_summajFloats__phpurs_exact([1.5, 2.25]),
      \\is_float(\\Demo\\majDemo_summajFloats__phpurs_exact([])),
      \\Demo\\majDemo_summajFoldr__phpurs_exact([2, 3, 4]),
    ];
    if ($got !== [true, false, false, true, false, false, true, false, 60, 0, 13, 3.75, true, 14]) {
      throw new \\Exception('mismatch: ' . json_encode($got));
    }
    `,
  );
});

test('phpurs-strings ASCII fast-paths: toLower, toUpper, and _toCodePointArray preserve Unicode parity', () => {
  const commonPhp = readFileSync(siblingPhp('phpurs-strings/src/Data/String/Common.php'), 'utf8')
    .replace(/^<\?php\s*/, '')
    .replace(/\breturn\s+\$exports\s*;/, '');
  const cpPhp = readFileSync(siblingPhp('phpurs-strings/src/Data/String/CodePoints.php'), 'utf8')
    .replace(/^<\?php\s*/, '')
    .replace(/\breturn\s+\$exports\s*;/, '');
  const out = runRawPhp(`<?php
$cExports = (function() {
  $exports = [];
  ${commonPhp}
  return $exports;
})();
$cpExports = (function() {
  $exports = [];
  ${cpPhp}
  return $exports;
})();
$toLower = $cExports['toLower'];
$toUpper = $cExports['toUpper'];
$toCP = $cpExports['_toCodePointArray'](null, null);
echo json_encode([
  $toLower('HelloWorld_2026!'),
  $toLower('ÉLÈVE ß'),
  $toUpper('HelloWorld_2026!'),
  $toUpper('élève'),
  $toCP(''),
  $toCP('Ab0!'),
  $toCP('a😀é'),
]);
`);
  assert.deepEqual(JSON.parse(out), [
    'helloworld_2026!',
    'élève ß',
    'HELLOWORLD_2026!',
    'ÉLÈVE',
    [],
    [65, 98, 48, 33],
    [97, 128512, 233],
  ]);
});
