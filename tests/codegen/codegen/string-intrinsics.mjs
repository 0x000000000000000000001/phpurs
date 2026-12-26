// Direct lowering of Data.String.{Regex, Common, CodePoints, CodeUnits} intrinsics
// and algebraic fusion of Data.Array.length (Data.String.Common.split ...).
import assert from 'node:assert/strict';
import test from 'node:test';
import { execPhpWithRuntime } from '../fixtures/runtime.mjs';
import {
  S,
  T,
  Just,
  Tuple,
  int as intTy,
  str as strTy,
  any as anyTy,
  typed,
  v,
  loc,
  lit,
  litStr,
  app,
  abs,
  nonRec,
  render,
  siblingPhp,
} from '../fixtures/tast-builders.mjs';

const arrStrTy = new T.Array(strTy);
const arrLen = (e) => new S.PrimOp(new S.Op1(S.OpArrayLength.value, e));
const fn = (name, args, ret, body) =>
  nonRec(
    name,
    typed(
      new T.Func(args, ret),
      new S.Abs(
        args.map((_, n) => new Tuple(new Just('x' + n), n)),
        typed(ret, body),
      ),
    ),
  );

test('CodeGen.Intrinsics.CodeUnits: singleton lowers to identity without FFI call', () => {
  const singleFn = abs([0], app(v('singleton', 'Data.String.CodeUnits'), [loc(0)]));
  const php = render([nonRec('single', singleFn)]);
  assert.doesNotMatch(php, /singleton/, 'expected CodeUnits.singleton lowered to identity');
});

test('CodeGen.Intrinsics.Strings: CodePoints, Common, Regex.replace, and length(split) fusion', () => {
  const a0 = loc(0);
  const a1 = loc(1);
  const a2 = loc(2);

  const php = render([
    fn('cpTakeStatic', [strTy], strTy, app(v('take', 'Data.String.CodePoints'), [lit(3), a0])),
    fn('cpTakeZero', [strTy], strTy, app(v('take', 'Data.String.CodePoints'), [lit(0), a0])),
    fn('cpTakeNeg', [strTy], strTy, app(v('take', 'Data.String.CodePoints'), [lit(-4), a0])),
    fn('cpTakeDyn', [intTy, strTy], strTy, app(v('take', 'Data.String.CodePoints'), [a0, a1])),
    fn('cpLen', [strTy], intTy, app(v('length', 'Data.String.CodePoints'), [a0])),
    fn('splitStatic', [strTy], arrStrTy, app(v('split', 'Data.String.Common'), [litStr('e'), a0])),
    fn('splitEmpty', [strTy], arrStrTy, app(v('split', 'Data.String.Common'), [litStr(''), a0])),
    fn('splitDyn', [strTy, strTy], arrStrTy, app(v('split', 'Data.String.Common'), [a0, a1])),
    fn(
      'splitLenStatic',
      [strTy],
      intTy,
      arrLen(app(v('split', 'Data.String.Common'), [litStr('aa'), a0])),
    ),
    fn(
      'splitLenEmpty',
      [strTy],
      intTy,
      arrLen(app(v('split', 'Data.String.Common'), [litStr(''), a0])),
    ),
    fn(
      'splitLenDyn',
      [strTy, strTy],
      intTy,
      arrLen(app(v('split', 'Data.String.Common'), [a0, a1])),
    ),
    fn(
      'repAll',
      [strTy, strTy, strTy],
      strTy,
      app(v('replaceAll', 'Data.String.Common'), [a0, a1, a2]),
    ),
    fn(
      'repFirst',
      [strTy, strTy, strTy],
      strTy,
      app(v('replace', 'Data.String.Common'), [a0, a1, a2]),
    ),
    fn('joinW', [strTy, arrStrTy], strTy, app(v('joinWith', 'Data.String.Common'), [a0, a1])),
    fn('trimS', [strTy], strTy, app(v('trim', 'Data.String.Common'), [a0])),
    fn('lowerS', [strTy], strTy, app(v('toLower', 'Data.String.Common'), [a0])),
    fn('upperS', [strTy], strTy, app(v('toUpper', 'Data.String.Common'), [a0])),
    fn(
      'rxReplace',
      [anyTy, strTy, strTy],
      strTy,
      app(v('replace', 'Data.String.Regex'), [a0, a1, a2]),
    ),
  ]);

  assert.match(php, /\\substr_count\(/, 'splitLen fuses to substr_count');
  assert.match(php, /\\preg_replace\(/, 'Regex.replace inlines preg_replace');
  assert.match(php, /\\mb_check_encoding\(/, 'CodePoints.take/length use ASCII fast path');
  assert.match(php, /\\explode\(/, 'Common.split uses explode');
  assert.match(php, /\\str_replace\(/, 'Common.replaceAll uses str_replace');
  assert.match(php, /\\implode\(/, 'Common.joinWith uses implode');

  const commonPhp = siblingPhp('phpurs-strings/src/Data/String/Common.php');
  const harness = `
  $__common = require ${JSON.stringify(commonPhp)};
  $GLOBALS['Data_String_Common_split'] = static function ($sep, $str = null) use ($__common) {
    return \\func_num_args() < 2
      ? static function ($s) use ($__common, $sep) { return ($__common['split'])($sep, $s); }
      : ($__common['split'])($sep, $str);
  };
  $GLOBALS['Data_String_CodePoints_take'] = static function ($n, $str = null) {
    $run = static function ($str) use ($n) {
      if ($n <= 0 || $str === '') return '';
      $len = \\strlen($str);
      $offset = 0; $cp = 0;
      while ($offset < $len && $cp < $n) {
        $c0 = \\ord($str[$offset]);
        $offset += $c0 < 0x80 ? 1 : ($c0 < 0xe0 ? 2 : ($c0 < 0xf0 ? 3 : 4));
        $cp++;
      }
      return \\substr($str, 0, $offset);
    };
    return \\func_num_args() < 2 ? $run : $run($str);
  };
  $GLOBALS['Data_String_CodePoints_length'] = static function ($str) {
    $len = \\strlen($str); $offset = 0; $cp = 0;
    while ($offset < $len) {
      $c0 = \\ord($str[$offset]);
      $offset += $c0 < 0x80 ? 1 : ($c0 < 0xe0 ? 2 : ($c0 < 0xf0 ? 3 : 4));
      $cp++;
    }
    return $cp;
  };
  $rxOnce = (object)['pcre' => "\\x01(hello|world)[0-9]+\\x01", 'isGlobal' => false];
  $rxAll  = (object)['pcre' => "\\x01(hello|world)[0-9]+\\x01", 'isGlobal' => true];
  $surrogate = "a\\xed\\xa0\\x80b";
  $out = [
    'takeAscii' => ($GLOBALS['Demo_cpTakeStatic'])("abcdef"),
    'takeShort' => ($GLOBALS['Demo_cpTakeStatic'])("hi"),
    'takeEmpty' => ($GLOBALS['Demo_cpTakeStatic'])(""),
    'takeZero' => ($GLOBALS['Demo_cpTakeZero'])("abcdef"),
    'takeNeg' => ($GLOBALS['Demo_cpTakeNeg'])("abcdef"),
    'takeUtf8' => ($GLOBALS['Demo_cpTakeStatic'])("éàüö"),
    'takeEmoji' => ($GLOBALS['Demo_cpTakeDyn'])(2)("🚀🎉abc"),
    'takeSurr2Hex' => \\bin2hex(($GLOBALS['Demo_cpTakeDyn'])(2)($surrogate)),
    'takeSurr1Hex' => \\bin2hex(($GLOBALS['Demo_cpTakeDyn'])(1)($surrogate)),
    'takeNulHex' => \\bin2hex(($GLOBALS['Demo_cpTakeDyn'])(3)("a\\x00bc")),
    'lenEmpty' => ($GLOBALS['Demo_cpLen'])(""),
    'lenAscii' => ($GLOBALS['Demo_cpLen'])("hello"),
    'lenUtf8' => ($GLOBALS['Demo_cpLen'])("éà🚀"),
    'lenSurr' => ($GLOBALS['Demo_cpLen'])($surrogate),
    'splitStatic' => ($GLOBALS['Demo_splitStatic'])("hello world e"),
    'splitEmpty' => ($GLOBALS['Demo_splitEmpty'])("abc"),
    'splitEmptyOnEmpty' => ($GLOBALS['Demo_splitEmpty'])(""),
    'splitEmptyUtf8' => ($GLOBALS['Demo_splitEmpty'])("éa"),
    'splitDynEmpty' => ($GLOBALS['Demo_splitDyn'])("")("ab"),
    'splitDynEmptyUtf8' => ($GLOBALS['Demo_splitDyn'])("")("éa"),
    'splitDynNonEmpty' => ($GLOBALS['Demo_splitDyn'])("aa")("aaa"),
    'splitLenOverlap3' => ($GLOBALS['Demo_splitLenStatic'])("aaa"),
    'splitLenOverlap4' => ($GLOBALS['Demo_splitLenStatic'])("aaaa"),
    'splitLenEmptyStr' => ($GLOBALS['Demo_splitLenStatic'])(""),
    'splitLenSepEmpty' => ($GLOBALS['Demo_splitLenEmpty'])("abc"),
    'splitLenSepEmpty0' => ($GLOBALS['Demo_splitLenEmpty'])(""),
    'splitLenSepEmptyUtf8' => ($GLOBALS['Demo_splitLenEmpty'])("é"),
    'splitLenSepEmptyEmoji' => ($GLOBALS['Demo_splitLenEmpty'])("🚀"),
    'splitLenDynEmpty' => ($GLOBALS['Demo_splitLenDyn'])("")("é"),
    'splitLenDynEmoji' => ($GLOBALS['Demo_splitLenDyn'])("🚀")("🚀a🚀b🚀"),
    'repAll' => ($GLOBALS['Demo_repAll'])("ab")("X")("ab1ab2ab"),
    'repFirst' => ($GLOBALS['Demo_repFirst'])("ab")("X")("ab1ab2ab"),
    'repFirstMiss' => ($GLOBALS['Demo_repFirst'])("zz")("X")("ab1ab2ab"),
    'joinW' => ($GLOBALS['Demo_joinW'])(",")(["a", "b", "c"]),
    'trimS' => ($GLOBALS['Demo_trimS'])("  hi\\t\\n "),
    'trimUnicode' => ($GLOBALS['Demo_trimS'])("\\u{00A0}\\u{FEFF}\\fhi\\u{2003}\\u{2028}"),
    'trimNulHex' => \\bin2hex(($GLOBALS['Demo_trimS'])("\\x00hi\\x00")),
    'trimSurrHex' => \\bin2hex(($GLOBALS['Demo_trimS'])(" \\u{FEFF}\\xed\\xa0\\x80\\u{00A0} ")),
    'lowerS' => ($GLOBALS['Demo_lowerS'])("ÉÀABC"),
    'upperS' => ($GLOBALS['Demo_upperS'])("éàabc"),
    'rxOnce' => ($GLOBALS['Demo_rxReplace'])($rxOnce)("X")("hello1 world2"),
    'rxAll' => ($GLOBALS['Demo_rxReplace'])($rxAll)("X")("hello1 world2"),
  ];
  echo \\json_encode($out);
`;

  const out = JSON.parse(execPhpWithRuntime(php, harness));
  assert.equal(out.takeAscii, 'abc');
  assert.equal(out.takeShort, 'hi');
  assert.equal(out.takeEmpty, '');
  assert.equal(out.takeZero, '');
  assert.equal(out.takeNeg, '');
  assert.equal(out.takeUtf8, 'éàü');
  assert.equal(out.takeEmoji, '🚀🎉');
  assert.equal(out.takeSurr2Hex, '61eda080');
  assert.equal(out.takeSurr1Hex, '61');
  assert.equal(out.takeNulHex, '610062');
  assert.equal(out.lenEmpty, 0);
  assert.equal(out.lenAscii, 5);
  assert.equal(out.lenUtf8, 3);
  assert.equal(out.lenSurr, 3);
  assert.deepEqual(out.splitStatic, ['h', 'llo world ', '']);
  assert.deepEqual(out.splitEmpty, ['a', 'b', 'c']);
  assert.deepEqual(out.splitEmptyOnEmpty, []);
  assert.deepEqual(out.splitEmptyUtf8, ['é', 'a']);
  assert.deepEqual(out.splitDynEmpty, ['a', 'b']);
  assert.deepEqual(out.splitDynEmptyUtf8, ['é', 'a']);
  assert.deepEqual(out.splitDynNonEmpty, ['', 'a']);
  assert.equal(out.splitLenOverlap3, 2);
  assert.equal(out.splitLenOverlap4, 3);
  assert.equal(out.splitLenEmptyStr, 1);
  assert.equal(out.splitLenSepEmpty, 3);
  assert.equal(out.splitLenSepEmpty0, 0);
  assert.equal(out.splitLenSepEmptyUtf8, 1);
  assert.equal(out.splitLenSepEmptyEmoji, 2);
  assert.equal(out.splitLenDynEmpty, 1);
  assert.equal(out.splitLenDynEmoji, 4);
  assert.equal(out.repAll, 'X1X2X');
  assert.equal(out.repFirst, 'X1ab2ab');
  assert.equal(out.repFirstMiss, 'ab1ab2ab');
  assert.equal(out.joinW, 'a,b,c');
  assert.equal(out.trimS, 'hi');
  assert.equal(out.trimUnicode, 'hi');
  assert.equal(out.trimNulHex, '00686900');
  assert.equal(out.trimSurrHex, 'eda080');
  assert.equal(out.lowerS, 'éàabc');
  assert.equal(out.upperS, 'ÉÀABC');
  assert.equal(out.rxOnce, 'X world2');
  assert.equal(out.rxAll, 'X X');
});

test('CodeGen.Intrinsics.Strings: Data.String.Common.trim handles large ASCII and Unicode whitespace runs', () => {
  const php = render([fn('trimS', [strTy], strTy, app(v('trim', 'Data.String.Common'), [loc(0)]))]);
  assert.match(php, /\+\+/, 'trim regex uses possessive quantifiers to avoid PCRE2 JIT overflow');
  assert.match(
    php,
    /\(\*SKIP\)\(\*FAIL\)/,
    'trim regex skips interior whitespace runs in linear time',
  );
  assert.match(php, /\/D'/, 'trim regex uses PCRE_DOLLAR_ENDONLY (/D)');

  const harness = `
  $fn = $GLOBALS['Demo_trimS'];
  $results = [];
  foreach ([1, 0] as $jit) {
    \\ini_set('pcre.jit', (string) $jit);
    $leadAscii = $fn(\\str_repeat(' ', 20000) . 'x');
    $trailAscii = $fn('x' . \\str_repeat(' ', 20000));
    $midAscii = $fn('a' . \\str_repeat(' ', 20000) . 'b');
    $onlyAscii = $fn(\\str_repeat(' ', 20000));
    $leadNbsp = $fn(\\str_repeat("\\xC2\\xA0", 20000) . 'x');
    $trailNbsp = $fn('x' . \\str_repeat("\\xC2\\xA0", 20000));
    $midNbsp = $fn('a' . \\str_repeat("\\xC2\\xA0", 20000) . 'b');
    $midMixed = $fn('a' . \\str_repeat(" \\xC2\\xA0\\xE2\\x80\\x80\\xE3\\x80\\x80\\xEF\\xBB\\xBF", 10000) . 'b');
    $nlTrail = $fn("a\\n");
    $nlMid = $fn("a\\nb\\n");
    $nlLongTrail = $fn('a' . \\str_repeat(' ', 10000) . "\\n");
    $nlLongMid = $fn('a' . \\str_repeat(' ', 10000) . "\\nb");
    $results["jit_$jit"] = [
      'leadAscii' => $leadAscii,
      'trailAscii' => $trailAscii,
      'midAsciiLen' => \\is_string($midAscii) ? \\strlen($midAscii) : -1,
      'midAsciiEnds' => \\is_string($midAscii) ? $midAscii[0] . $midAscii[-1] : '',
      'onlyAscii' => $onlyAscii,
      'leadNbsp' => $leadNbsp,
      'trailNbsp' => $trailNbsp,
      'midNbspLen' => \\is_string($midNbsp) ? \\strlen($midNbsp) : -1,
      'midMixedLen' => \\is_string($midMixed) ? \\strlen($midMixed) : -1,
      'nlTrail' => $nlTrail,
      'nlMid' => $nlMid,
      'nlLongTrail' => $nlLongTrail,
      'nlLongMidLen' => \\is_string($nlLongMid) ? \\strlen($nlLongMid) : -1,
      'lastErr' => \\preg_last_error(),
    ];
  }
  echo \\json_encode($results);
`;

  const out = JSON.parse(execPhpWithRuntime(php, harness));
  for (const key of ['jit_1', 'jit_0']) {
    const r = out[key];
    assert.equal(r.leadAscii, 'x', key);
    assert.equal(r.trailAscii, 'x', key);
    assert.equal(r.midAsciiLen, 20002, key);
    assert.equal(r.midAsciiEnds, 'ab', key);
    assert.equal(r.onlyAscii, '', key);
    assert.equal(r.leadNbsp, 'x', key);
    assert.equal(r.trailNbsp, 'x', key);
    assert.equal(r.midNbspLen, 40002, key);
    assert.equal(r.midMixedLen, 120002, key);
    assert.equal(r.nlTrail, 'a', key);
    assert.equal(r.nlMid, 'a\nb', key);
    assert.equal(r.nlLongTrail, 'a', key);
    assert.equal(r.nlLongMidLen, 10003, key);
    assert.equal(r.lastErr, 0, key);
  }
});
