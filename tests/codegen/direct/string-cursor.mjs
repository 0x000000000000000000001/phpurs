// Regression tests for the StringCursor PHP pass: ASCII cursor fast-path,
// UTF-16 fallback, negative/over-length drop clamping, devirtualized countPrefix
// predicates, and CodeUnits length MRU caching.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Just,
  Tuple,
  v,
  loc,
  lit,
  litStr,
  app,
  abs,
  prop,
  justVal0,
  add,
  eqChar,
  isTag,
  codeUnitsStub,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('StringCursor: ASCII fast-path, UTF-16 fallback, drop clamping, and CodeUnits length MRU cache', () => {
  // StringCursor TCO loop: uncons + countPrefix + drop (including negative/huge drop) + length.
  const isLowerA = new Tuple('isLowerA', abs([0], eqChar(loc(0), litStr('a'))));
  const scanRuns = new Tuple(
    'scanRuns',
    abs(
      [0, 1, 2],
      new S.Let(
        new Just('u'),
        3,
        app(v('uncons', 'Data.String.CodeUnits'), [loc(0)]),
        new S.Branch(
          [
            new S.Pair(isTag('Nothing', 'Data.Maybe', loc(3, 'u')), loc(2)),
            new S.Pair(
              isTag('Just', 'Data.Maybe', loc(3, 'u')),
              new S.Branch(
                [
                  new S.Pair(
                    app(v('isLowerA'), [prop(justVal0(loc(3, 'u')), 'head')]),
                    new S.Let(
                      new Just('cnt'),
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
                    ),
                  ),
                ],
                app(v('scanRuns'), [
                  prop(justVal0(loc(3, 'u')), 'tail'),
                  loc(1),
                  add(loc(2), lit(100)),
                ]),
              ),
            ),
          ],
          new S.Fail('unreachable'),
        ),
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
// StringCursor: empty, ASCII, negative drop, over-length drop, UTF-8 + surrogate pair fallback
if (\\Demo\\majDemo_scanmajRuns('', 0, 0) !== 0) throw new \\Exception('scanRuns empty');
// "aaabaa": 'a' run(3) + len("aabaa")=5 -> drop(2,"aabaa")="baa"; 'b' +100; 'a' run(2)+len("a")=1 -> drop(1,"a")="" => 3+5+100+2+1 = 111
if (\\Demo\\majDemo_scanmajRuns('aaabaa', 0, 0) !== 111) throw new \\Exception('scanRuns ascii: ' . \\Demo\\majDemo_scanmajRuns('aaabaa', 0, 0));
// Negative drop: drop(cnt + (-10)) clamps to 0, so "aa" -> 'a' cnt=1, tail="a", drop(-9,"a")="a", next 'a' cnt=0, tail="", drop(-10,"")="" => (2+1)+(1+0) = 4
if (\\Demo\\majDemo_scanmajRuns('aa', -10, 0) !== 4) throw new \\Exception('scanRuns neg drop: ' . \\Demo\\majDemo_scanmajRuns('aa', -10, 0));
// Huge drop: drop(cnt + 999) clamps to len -> "aab" stops after first 'a' run: 2 + 2 = 4
if (\\Demo\\majDemo_scanmajRuns('aab', 999, 0) !== 4) throw new \\Exception('scanRuns huge drop: ' . \\Demo\\majDemo_scanmajRuns('aab', 999, 0));
// UTF-8 & surrogate pair fallback: "aa\\xC3\\xA9a": 'a' cnt=1, tail="a\\xC3\\xA9a" (len 3) -> drop(1)="\\xC3\\xA9a"; 'é' +100; 'a' cnt=0, tail="" (len 0) => 2+3+100+1+0 = 106
if (\\Demo\\majDemo_scanmajRuns("aa\\xC3\\xA9a", 0, 0) !== 106) throw new \\Exception('scanRuns utf8: ' . \\Demo\\majDemo_scanmajRuns("aa\\xC3\\xA9a", 0, 0));
// phpurs_cu_length MRU cache: empty, ASCII, UTF-8, astral surrogate (2 code units), alternating strings
$u1 = "a\\xC3\\xA9\\xF0\\x9F\\x98\\x80b"; // 1 + 1 + 2 + 1 = 5 code units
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
      new S.Let(
        new Just('c'),
        2,
        app(v('charAt', 'Data.String.CodeUnits'), [loc(1), loc(0)]),
        new S.Branch(
          [
            new S.Pair(
              isTag('Just', 'Data.Maybe', loc(2, 'c')),
              new S.Branch(
                [
                  new S.Pair(
                    eqChar(justVal0(loc(2, 'c')), litStr(' ')),
                    app(v('skipSpaces'), [loc(0), add(loc(1), lit(1))]),
                  ),
                ],
                loc(1),
              ),
            ),
          ],
          loc(1),
        ),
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
