// Regression tests for Phpurs.PhpPass.RegexCursor and its interaction with
// StringCursor.AsciiIndex and phpurs-strings/Regex.php pcreG compilation.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import * as RegexCursor from '../../../output/Phpurs.PhpPass.RegexCursor/index.js';
import * as StringCursor from '../../../output/Phpurs.PhpPass.StringCursor/index.js';
import { execPhpCode, stripPhpModuleWrapper } from '../fixtures/runtime.mjs';
import { siblingPhp } from '../fixtures/tast-builders.mjs';
import {
  v,
  int,
  str,
  bin,
  assign,
  ret,
  prop,
  idx,
  instOf,
  if_,
  label,
  goto_,
  throw_,
  namedCall,
  fn,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

const justCls = '\\Data\\Maybe\\Data_Maybe_Just';
const nothingCls = '\\Data\\Maybe\\Data_Maybe_Nothing';

function makeTokenizerDecl(identifier, loopLabel, { withThrow = true } = {}) {
  return fn(
    identifier,
    ['re', 'rem', 'acc'],
    [
      label(loopLabel),
      if_(bin('===', v('rem'), str('')), [ret(v('acc'))]),
      assign('m', namedCall('\\Data\\String\\Regex\\phpurs_regex_match', [v('re'), v('rem')])),
      if_(instOf(v('m'), justCls), [
        assign('g0', idx(prop(v('m'), 'value0'), int(0))),
        if_(instOf(v('g0'), justCls), [
          assign(
            'len',
            namedCall('\\Data\\String\\CodeUnits\\phpurs_cu_length', [prop(v('g0'), 'value0')]),
          ),
          if_(bin('>', v('len'), int(0)), [
            assign(
              'rem',
              namedCall('\\Data\\String\\CodeUnits\\phpurs_cu_drop', [v('rem'), v('len')]),
            ),
            assign('acc', bin('+', v('acc'), v('len'))),
            goto_(loopLabel),
          ]),
          ret(v('acc')),
        ]),
        ...(withThrow
          ? [if_(instOf(v('g0'), nothingCls), [ret(v('acc'))]), throw_(str('fail'))]
          : [ret(v('acc'))]),
      ]),
      ...(withThrow
        ? [if_(instOf(v('m'), nothingCls), [ret(v('acc'))]), throw_(str('fail'))]
        : [ret(v('acc'))]),
    ],
    'int',
  );
}

test('RegexCursor & pcreG: ASCII cursor, UTF-8 fallback, and unsafe regex refusals', () => {
  const file = makePhpFile('RcTest', [makeTokenizerDecl('RcTest_tok', 'tco_loop_tok')]);
  const php = printPhp(RegexCursor.optimize(file));
  assert.match(php, /\\preg_match\(\$__rc_pcre/, 'expected RegexCursor fast path');
  assert.match(php, /isset\(\(\$re\)->\{'pcreG'\}\)/, 'expected pcreG guard');

  const regexPhp = readFileSync(siblingPhp('phpurs-strings/src/Data/String/Regex.php'), 'utf8')
    .replace(/^<\?php\s*/, '')
    .replace(/\breturn\s+\$exports\s*;/, '');

  const out = execPhpCode(`<?php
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
  ${stripPhpModuleWrapper(php)}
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
`);
  assert.equal(out, JSON.stringify([true, false, false, false, false, true, 11, 8, 2]));
});

test('StringCursor.AsciiIndex & RegexCursor: StringCursor leaves RegexCursor loops untouched', () => {
  const regexDecl = makeTokenizerDecl('Demo_tok', 'tco_loop_Demo_tok', { withThrow: false });
  const afterStringCursor = StringCursor.optimize(makePhpFile('Demo', [regexDecl]));
  const afterRegexCursor = RegexCursor.optimize(afterStringCursor);
  const regexPhp = printPhp(afterRegexCursor);
  assert.match(
    regexPhp,
    /__rc_off/,
    'RegexCursor fires after StringCursor without drop interference',
  );
});
