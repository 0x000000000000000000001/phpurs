// Regression tests for native PHP FFI currying wrappers and sibling phpurs-*
// FFI runtime helpers (CodeUnits, Common, CodePoints, Regex, Int/Number,
// Record.Unsafe.Union, Lazy, and Traversable StateT).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { genForeignModule } from '../../../output/Phpurs.Foreign/index.js';
import { execPhpCode } from '../fixtures/runtime.mjs';
import {
  T,
  Just,
  Tuple,
  int,
  fromFoldable,
  foldableArray,
  siblingPhp,
  runPhp,
} from '../fixtures/tast-builders.mjs';

test('Foreign: curried PHP FFI arity & fast partial application without curry_fallback', () => {
  const ffiSource = `<?php
$exports['makeAdder'] = function ($tag) {
    return static function ($x, $y = null) use ($tag) {
        if (\\func_num_args() < 2) {
            return static function ($y) use ($tag, $x) { return $tag + $x + $y; };
        }
        return $tag + $x + $y;
    };
};
$exports['triSum'] = function ($a, $b, $c) {
    return $a + $b + $c;
};
return $exports;
`;
  const bindings = fromFoldable(T.ordIdent)(foldableArray)([
    new Tuple('makeAdder', new Just(new T.Func([int, int, int], int))),
    new Tuple('triSum', new Just(new T.Func([int, int, int], int))),
  ]);
  const out = genForeignModule({ moduleName: 'Demo', bindings, source: ffiSource });
  assert.deepEqual(out.errors, []);
  assert.match(
    out.code,
    /function majDemo_makemajAdder__phpurs_exact\(int \$v0\)/,
    'curried FFI uses declared arity 1',
  );
  assert.match(out.code, /if \(\$__num === 2\)/, '3-arg FFI wrapper has fast 2-of-3 partial path');
  assert.match(out.code, /if \(\$__num === 1\)/, '3-arg FFI wrapper has fast 1-of-3 partial path');

  runPhp(
    `<?php\nnamespace Demo;\n${out.code}`,
    `
$adder = \\Demo\\majDemo_makemajAdder(100);
if ($adder(20, 3) !== 123 || ($adder(20))(3) !== 123) throw new \\Exception('curried FFI partial');
if (\\Demo\\majDemo_makemajAdder(100, 20, 3) !== 123) throw new \\Exception('curried FFI over-app');
$p1 = \\Demo\\majDemo_trimajSum(1);
$p2 = \\Demo\\majDemo_trimajSum(1, 2);
if ($p1(2, 3) !== 6 || ($p1(2))(3) !== 6 || $p2(3) !== 6) throw new \\Exception('3-arg FFI partial paths');
`,
  );
});

test('FFI runtime: CodeUnits cache, Int/Number fromString, Union, Lazy, Traversable StateT & Regex helpers', () => {
  const out = execPhpCode(
    `<?php
namespace Data\\Maybe {
  final class Data_Maybe_Nothing { public static $instance; }
  Data_Maybe_Nothing::$instance = new Data_Maybe_Nothing();
  final class Data_Maybe_Just { public function __construct(public $value0) {} }
  $GLOBALS['Data_Maybe_Nothing'] = Data_Maybe_Nothing::$instance;
  $GLOBALS['Data_Maybe_Just'] = static fn($x) => new Data_Maybe_Just($x);
}
namespace Data\\Tuple {
  final class Data_Tuple_Tuple { public function __construct(public $value0, public $value1) {} }
}
namespace Control\\Monad\\State\\Trans {
  $GLOBALS['Control_Monad_State_Trans_StateT'] = static fn($x) => $x;
}
namespace Data\\String\\CodeUnits {
  $cu = eval('namespace Data\\String\\CodeUnits; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-strings/src/Data/String/CodeUnits.php')}')));
  $mixed = "abc\\xC3\\xA9def";
  if (phpurs_cu_char_at($mixed, 2) !== 'c') throw new \\Exception('cu mixed ascii');
  if (phpurs_cu_char_at($mixed, 3) !== "\\xC3\\xA9") throw new \\Exception('cu mixed utf8');
  if (phpurs_cu_char_at($mixed, 4) !== 'd') throw new \\Exception('cu mixed after utf8');
  $sur = "a\\xF0\\x9F\\x98\\x80b";
  if (phpurs_cu_length($sur) !== 4) throw new \\Exception('cu surrogate length');
  if (phpurs_cu_char_at($sur, 3) !== 'b') throw new \\Exception('cu after surrogate');
  $ascii = "hello_world 123";
  if (phpurs_cu_char_at($ascii, 0) !== 'h' || phpurs_cu_char_at($ascii, 14) !== '3' || phpurs_cu_char_at($ascii, 15) !== null) {
    throw new \\Exception('cu ascii cache');
  }
  if (phpurs_cu_count_prefix(static fn($c) => $c >= 'a' && $c <= 'z', $ascii) !== 5) {
    throw new \\Exception('cu countPrefix');
  }
}
namespace Data\\String\\Regex {
  $rx = eval('namespace Data\\String\\Regex; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-strings/src/Data/String/Regex.php')}')));
  $re = (($rx['regexImpl'])(static fn($e) => null, static fn($r) => $r))('[0-9]+', 'g');
  $m = phpurs_regex_match($re, 'a12b345');
  if (!($m instanceof \\Data\\Maybe\\Data_Maybe_Just) || count($m->value0) !== 2) throw new \\Exception('regex match');
  if (phpurs_regex_replace($re, 'X', 'a12b345') !== 'aXbX') throw new \\Exception('regex replace');
  $rb = phpurs_regex_replace_by($re, static fn($s, $g) => '[' . $s . ']', 'a12b345');
  if ($rb !== 'a[12]b[345]') throw new \\Exception("regex replace_by: $rb");
  $sr = phpurs_regex_search($re, 'ab99');
  if (!($sr instanceof \\Data\\Maybe\\Data_Maybe_Just) || $sr->value0 !== 2) throw new \\Exception('regex search');
  $miss = phpurs_regex_search($re, 'abc');
  if (!($miss instanceof \\Data\\Maybe\\Data_Maybe_Nothing)) throw new \\Exception('regex search miss');
}
namespace Data\\Int {
  $intFfi = eval('namespace Data\\Int; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-integers/src/Data/Int.php')}')));
  $cases = [
    ['', null], ['-', null], ['+', null], ['123a', null], [' 1', null],
    ['0', 0], ['-0', 0], ['+42', 42], ['-42', -42], ['007', 7],
    ['000000000000001', 1], ['2147483647', 2147483647], ['-2147483648', -2147483648],
    ['2147483648', null], ['-2147483649', null],
  ];
  foreach ($cases as [$s, $want]) {
    $r = phpurs_int_from_string_10($s);
    $got = $r instanceof \\Data\\Maybe\\Data_Maybe_Just ? $r->value0 : null;
    if ($got !== $want) throw new \\Exception("int_from_string($s): got=" . var_export($got, true));
  }
}
namespace Data\\Number {
  $numFfi = eval('namespace Data\\Number; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-numbers/src/Data/Number.php')}')));
  $cases = [
    ['123.45', 123.45], [' 12.5 ', 12.5], ['.5', 0.5], ['5.', 5.0],
    ['123abc', 123.0], ['1e500', null], ['', null], ['NaN', null], ['Infinity', null],
  ];
  foreach ($cases as [$s, $want]) {
    $r = phpurs_number_from_string($s);
    $got = $r instanceof \\Data\\Maybe\\Data_Maybe_Just ? $r->value0 : null;
    if ($got !== $want) throw new \\Exception("number_from_string($s): got=" . var_export($got, true));
  }
}
namespace Record\\Unsafe\\Union {
  $u = eval('namespace Record\\Unsafe\\Union; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-record/src/Record/Unsafe/Union.php')}')));
  $res = ($u['unsafeUnionFn'])((object)['a' => null, '0' => 'left'], (object)['a' => 1, 'b' => 2, '0' => 'right']);
  if (!property_exists($res, 'a') || $res->a !== null || $res->b !== 2 || $res->{'0'} !== 'left') {
    throw new \\Exception('unsafeUnionFn null/numeric parity');
  }
}
namespace Data\\Lazy {
  eval('namespace Data\\Lazy; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-lazy/src/Data/Lazy.php')}')));
  $ofNull = Phpurs_Lazy::of(null);
  if (!$ofNull->done || $ofNull->force() !== null) throw new \\Exception('Lazy::of(null)');
  $runs = 0;
  $lz = new Phpurs_Lazy(static function() use (&$runs) { $runs++; return 99; });
  if ($lz->force() !== 99 || $lz->force() !== 99 || $runs !== 1) throw new \\Exception('Lazy memo');
}
namespace Data\\Traversable {
  $t = eval('namespace Data\\Traversable; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-foldable-traversable/src/Data/Traversable.php')}')));
  $stPure = static fn($a) => static fn($s) => new \\Data\\Tuple\\Data_Tuple_Tuple($a, $s);
  $stMap = static fn($f, $m) => static fn($s) => (static function($r) use ($f) { return new \\Data\\Tuple\\Data_Tuple_Tuple($f($r->value0), $r->value1); })($m($s));
  $stApply = static fn($mf, $ma) => static fn($s) => (static function($rf) use ($ma) {
    $ra = $ma($rf->value1);
    return new \\Data\\Tuple\\Data_Tuple_Tuple(($rf->value0)($ra->value0), $ra->value1);
  })($mf($s));
  $travState = ($t['traverseArrayImpl'])($stApply, $stMap, $stPure);
  $step = static fn($x) => static fn($s) => new \\Data\\Tuple\\Data_Tuple_Tuple($x + $s, $s + 1);
  $r = $travState($step, [10, 20, 30], 1);
  if ($r->value0 !== [11, 22, 33] || $r->value1 !== 4) throw new \\Exception('StateT traverse mismatch');
  $empty = $travState($step, [], 7);
  if ($empty->value0 !== [] || $empty->value1 !== 7) throw new \\Exception('StateT empty mismatch');
  $arrPure = static fn($a) => [$a];
  $arrMap = static fn($f, $xs) => array_map($f, $xs);
  $arrApply = static function($fs, $xs) { $o = []; foreach ($fs as $f) foreach ($xs as $x) $o[] = $f($x); return $o; };
  $travArr = ($t['traverseArrayImpl'])($arrApply, $arrMap, $arrPure);
  $ar = $travArr(static fn($x) => [$x, -$x], [1, 2]);
  if ($ar !== [[1, 2], [1, -2], [-1, 2], [-1, -2]]) throw new \\Exception('Array traverse fallback failed');
  echo "OK\\n";
}
`,
    { raw: true },
  );
  assert.equal(out, 'OK\n');
});

test('phpurs-strings ASCII fast-paths: toLower, toUpper, and _toCodePointArray preserve Unicode parity', () => {
  const commonPhp = readFileSync(siblingPhp('phpurs-strings/src/Data/String/Common.php'), 'utf8')
    .replace(/^<\?php\s*/, '')
    .replace(/\breturn\s+\$exports\s*;/, '');
  const cpPhp = readFileSync(siblingPhp('phpurs-strings/src/Data/String/CodePoints.php'), 'utf8')
    .replace(/^<\?php\s*/, '')
    .replace(/\breturn\s+\$exports\s*;/, '');
  const out = execPhpCode(`<?php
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

test('phpurs-strings CodeUnits: phpurs_cu_is_ascii_prefix 1-slot ASCII cache', () => {
  const cuPath = siblingPhp('phpurs-strings/src/Data/String/CodeUnits.php');
  const out = execPhpCode(`<?php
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
