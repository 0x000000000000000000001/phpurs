// Regression tests for the StringCursor PHP pass:
// - Uncons ASCII cursor fast-path, UTF-16 fallback, drop clamping, devirtualized countPrefix,
//   and CodeUnits length MRU caching
// - StringCursor.AsciiIndex: charAt-indexed TCO loops, mid-body TCO labels with control-flow
//   prefix guards, inline 1-slot ASCII cache for charAt/slice/take.
// (RegexCursor tests live in string-regex-cursor.mjs.)
import assert from 'node:assert/strict';
import test from 'node:test';
import * as StringCursor from '../../../output/Phpurs.PhpPass.StringCursor/index.js';
import { execPhpCode, stripPhpModuleWrapper } from '../fixtures/runtime.mjs';
import {
  Tuple,
  v,
  loc,
  lit,
  litStr,
  app,
  abs,
  let_,
  branch,
  fail,
  prop,
  justVal0,
  add,
  eqChar,
  isTag,
  codeUnitsStub,
  siblingPhp,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';
import {
  Ast,
  v as pVar,
  int as pInt,
  str as pStr,
  bin,
  assign,
  ret,
  if_,
  label,
  goto_,
  namedCall,
  globalVar,
  call,
  fn,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

test('StringCursor: ASCII fast-path, UTF-16 fallback, drop clamping, and CodeUnits length MRU cache', () => {
  const isLowerA = new Tuple('isLowerA', abs([0], eqChar(loc(0), litStr('a'))));
  const scanRuns = new Tuple(
    'scanRuns',
    abs(
      [0, 1, 2],
      let_(
        3,
        app(v('uncons', 'Data.String.CodeUnits'), [loc(0)]),
        branch(
          [
            [isTag('Nothing', 'Data.Maybe', loc(3, 'u')), loc(2)],
            [
              isTag('Just', 'Data.Maybe', loc(3, 'u')),
              branch(
                [
                  [
                    app(v('isLowerA'), [prop(justVal0(loc(3, 'u')), 'head')]),
                    let_(
                      4,
                      app(v('countPrefix', 'Data.String.CodeUnits'), [
                        v('isLowerA'),
                        prop(justVal0(loc(3, 'u')), 'tail'),
                      ]),
                      app(v('scanRuns'), [
                        app(v('drop', 'Data.String.CodeUnits'), [
                          add(loc(4, 'cnt'), loc(1)),
                          prop(justVal0(loc(3, 'u')), 'tail'),
                        ]),
                        loc(1),
                        add(
                          add(loc(2), add(lit(1), loc(4, 'cnt'))),
                          app(v('length', 'Data.String.CodeUnits'), [
                            prop(justVal0(loc(3, 'u')), 'tail'),
                          ]),
                        ),
                      ]),
                      'cnt',
                    ),
                  ],
                ],
                app(v('scanRuns'), [
                  prop(justVal0(loc(3, 'u')), 'tail'),
                  loc(1),
                  add(loc(2), lit(100)),
                ]),
              ),
            ],
          ],
          fail('unreachable'),
        ),
        'u',
      ),
    ),
  );

  const php = render([
    { recursive: false, bindings: [isLowerA] },
    { recursive: true, bindings: [scanRuns] },
  ]);

  const scanSec = php.slice(php.indexOf('// Demo_scanRuns'));
  assert.match(scanSec, /phpurs_cu_is_ascii_prefix/, 'StringCursor emits ASCII fast-path guard');
  assert.match(scanSec, /_sc_ascii:/, 'StringCursor suffixes duplicated labels');
  assert.match(
    scanSec,
    /majDemo_ismajLowermajA__phpurs_exact\(\(\$x0_0\)\[\$__sc_k_/,
    'StringCursor devirtualizes module-local countPrefix predicate in while loop',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_scanmajRuns('', 0, 0) !== 0) throw new \\Exception('scanRuns empty');
if (\\Demo\\majDemo_scanmajRuns('aaabaa', 0, 0) !== 111) throw new \\Exception('scanRuns ascii: ' . \\Demo\\majDemo_scanmajRuns('aaabaa', 0, 0));
if (\\Demo\\majDemo_scanmajRuns('aa', -10, 0) !== 4) throw new \\Exception('scanRuns neg drop: ' . \\Demo\\majDemo_scanmajRuns('aa', -10, 0));
if (\\Demo\\majDemo_scanmajRuns('aab', 999, 0) !== 4) throw new \\Exception('scanRuns huge drop: ' . \\Demo\\majDemo_scanmajRuns('aab', 999, 0));
if (\\Demo\\majDemo_scanmajRuns("aa\\xC3\\xA9a", 0, 0) !== 106) throw new \\Exception('scanRuns utf8: ' . \\Demo\\majDemo_scanmajRuns("aa\\xC3\\xA9a", 0, 0));
$u1 = "a\\xC3\\xA9\\xF0\\x9F\\x98\\x80b";
$u2 = "hello";
if (\\Data\\String\\CodeUnits\\phpurs_cu_length('') !== 0) throw new \\Exception('cu_len empty');
if (\\Data\\String\\CodeUnits\\phpurs_cu_length($u1) !== 5 || \\Data\\String\\CodeUnits\\phpurs_cu_length($u1) !== 5) throw new \\Exception('cu_len unicode MRU');
if (\\Data\\String\\CodeUnits\\phpurs_cu_length($u2) !== 5 || \\Data\\String\\CodeUnits\\phpurs_cu_length($u1) !== 5) throw new \\Exception('cu_len alternating');
`,
    codeUnitsStub,
  );
});

test('StringCursor.AsciiIndex: hoists ASCII check for charAt-indexed TCO loops with UTF-8 fallback', () => {
  const skipSpaces = new Tuple(
    'skipSpaces',
    abs(
      [0, 1],
      let_(
        2,
        app(v('charAt', 'Data.String.CodeUnits'), [loc(1), loc(0)]),
        branch(
          [
            [
              isTag('Just', 'Data.Maybe', loc(2, 'c')),
              branch(
                [
                  [
                    eqChar(justVal0(loc(2, 'c')), litStr(' ')),
                    app(v('skipSpaces'), [loc(0), add(loc(1), lit(1))]),
                  ],
                ],
                loc(1),
              ),
            ],
          ],
          loc(1),
        ),
        'c',
      ),
    ),
  );

  const php = render([{ recursive: true, bindings: [skipSpaces] }]);
  const sec = php.slice(php.indexOf('// Demo_skipSpaces'));
  assert.match(sec, /\$__cu_asc_/, 'AsciiIndex hoists ASCII prefix check before loop label');
  assert.match(sec, /\$__cu_len_/, 'AsciiIndex hoists strlen before loop label');

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_skipmajSpaces('   abc', 0) !== 3) throw new \\Exception('ascii skipSpaces');
if (\\Demo\\majDemo_skipmajSpaces('   ', 0) !== 3) throw new \\Exception('ascii all spaces');
if (\\Demo\\majDemo_skipmajSpaces("  \\xC3\\xA9 ", 0) !== 2) throw new \\Exception('utf8 fallback skipSpaces');
`,
    codeUnitsStub,
  );
});

test('StringCursor.AsciiIndex: mid-body TCO label, control-flow prefix guard, and UTF-8 fallback', () => {
  const scanDecl = fn(
    'AscTest_scan',
    [
      { name: 's', type_: 'string' },
      { name: 'lim', type_: 'int' },
    ],
    [
      if_(bin('<=', pVar('lim'), pInt(0)), [ret(pStr(''))]),
      assign('i', pInt(0)),
      assign('out', pStr('')),
      label('tco_loop_scan'),
      if_(
        bin('>=', pVar('i'), namedCall('\\Data\\String\\CodeUnits\\phpurs_cu_length', [pVar('s')])),
        [ret(pVar('out'))],
      ),
      assign(
        'ch',
        namedCall('\\Data\\String\\CodeUnits\\phpurs_cu_char_at', [pVar('s'), pVar('i')]),
      ),
      assign('out', bin('.', pVar('out'), pVar('ch'))),
      assign('i', bin('+', pVar('i'), pInt(1))),
      goto_('tco_loop_scan'),
    ],
    'string',
  );
  const php = printPhp(StringCursor.optimize(makePhpFile('AscTest', [scanDecl])));
  assert.match(php, /\$__cu_asc_s/, 'expected AsciiIndex hoisted for mid-body tco_loop_*');
  assert.ok(
    php.indexOf('if (($lim <= 0))') < php.indexOf('$__cu_len_s ='),
    'expected init placed after control-flow prefix early exit',
  );
  const out = execPhpCode(`<?php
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
  ${stripPhpModuleWrapper(php)}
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

test('StringCursor.AsciiIndex: emits inline 1-slot ASCII cache for charAt and slice', () => {
  const fnDecl = fn(
    'Demo_peekSlice',
    [{ name: 's', type_: 'string' }, 'i'],
    [
      assign(
        'ch',
        namedCall('\\Data\\String\\CodeUnits\\phpurs_cu_char_at', [pVar('s'), pVar('i')]),
      ),
      assign(
        'sub',
        call(globalVar(['Data', 'String', 'CodeUnits'], 'slice'), [
          pVar('i'),
          bin('+', pVar('i'), pInt(2)),
          pVar('s'),
        ]),
      ),
      ret(new Ast.PhpArray([pVar('ch'), pVar('sub')])),
    ],
  );
  const php = printPhp(StringCursor.optimize(makePhpFile('Demo', [fnDecl])));
  assert.match(php, /__phpurs_ascii_s/, 'expected inline 1-slot ASCII cache check');
  assert.match(php, /\\substr/, 'expected inline \\substr on ASCII slice hit');
});

test('StringCursor.AsciiIndex: emits inline ASCII cache for CodeUnits.take', () => {
  const takeDecl = fn(
    'Demo_takeWrap',
    ['n', 's'],
    [ret(call(globalVar(['Data', 'String', 'CodeUnits'], 'take'), [pVar('n'), pVar('s')]))],
  );
  const takePhp = printPhp(StringCursor.optimize(makePhpFile('Demo', [takeDecl])));
  assert.match(takePhp, /__phpurs_ascii_s/, 'CodeUnits.take emits inline ASCII cache check');
  assert.match(
    takePhp,
    /\\substr\(\$s, 0, \$n\)/,
    'CodeUnits.take uses \\substr on cached ASCII strings',
  );

  const cuPath = siblingPhp('phpurs-strings/src/Data/String/CodeUnits.php');
  const takeBody = stripPhpModuleWrapper(takePhp);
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
  const out = execPhpCode(`<?php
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
