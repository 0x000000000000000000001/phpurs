// Direct lowering of Data.String.{Regex, Common, CodePoints} intrinsics and
// algebraic fusion of Data.Array.length (Data.String.Common.split ...).
// Run after npm run build.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { empty as emptySet } from '../../../output/Data.Set/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const strTy = T.String.value;
const intTy = T.Int.value;
const arrStrTy = new T.Array(strTy);
const anyTy = T.Any.value;
const s = (v) => new S.Lit(new T.LitString(v));
const i = (n) => new S.Lit(new T.LitInt(n));
const local = (name, lvl) => new S.Local(new Just(name), lvl);
const qvar = (mod, name) => new S.Var(new T.Qualified(new Just(mod), name));
const app = (f, args) => new S.App(f, args);
const arrLen = (e) => new S.PrimOp(new S.Op1(S.OpArrayLength.value, e));
const typed = (ty, expr) => new S.Typed(ty, expr);
const fn = (name, args, ret, body) =>
  new Tuple(
    name,
    typed(
      new T.Func(args, ret),
      new S.Abs(
        args.map((_, n) => new Tuple(new Just('x' + n), n)),
        typed(ret, body),
      ),
    ),
  );

const mod = (bindings) => ({
  name: 'Demo',
  bindings: bindings.map((b) => ({ recursive: false, bindings: [b] })),
  dataDecls: [],
  foreign: emptyMap,
  exports: emptySet,
  imports: emptySet,
  dataTypes: emptyMap,
  comments: [],
  reExports: emptySet,
  classDecls: [],
  implementations: emptyMap,
  directives: emptyMap,
});

const a0 = local('x0', 0);
const a1 = local('x1', 1);
const a2 = local('x2', 2);

const file = translate([])(
  mod([
    fn('cpTakeStatic', [strTy], strTy, app(qvar('Data.String.CodePoints', 'take'), [i(3), a0])),
    fn('cpTakeZero', [strTy], strTy, app(qvar('Data.String.CodePoints', 'take'), [i(0), a0])),
    fn('cpTakeNeg', [strTy], strTy, app(qvar('Data.String.CodePoints', 'take'), [i(-4), a0])),
    fn('cpTakeDyn', [intTy, strTy], strTy, app(qvar('Data.String.CodePoints', 'take'), [a0, a1])),
    fn('cpLen', [strTy], intTy, app(qvar('Data.String.CodePoints', 'length'), [a0])),
    fn('splitStatic', [strTy], arrStrTy, app(qvar('Data.String.Common', 'split'), [s('e'), a0])),
    fn('splitEmpty', [strTy], arrStrTy, app(qvar('Data.String.Common', 'split'), [s(''), a0])),
    fn('splitDyn', [strTy, strTy], arrStrTy, app(qvar('Data.String.Common', 'split'), [a0, a1])),
    fn(
      'splitLenStatic',
      [strTy],
      intTy,
      arrLen(app(qvar('Data.String.Common', 'split'), [s('aa'), a0])),
    ),
    fn(
      'splitLenEmpty',
      [strTy],
      intTy,
      arrLen(app(qvar('Data.String.Common', 'split'), [s(''), a0])),
    ),
    fn(
      'splitLenDyn',
      [strTy, strTy],
      intTy,
      arrLen(app(qvar('Data.String.Common', 'split'), [a0, a1])),
    ),
    fn(
      'repAll',
      [strTy, strTy, strTy],
      strTy,
      app(qvar('Data.String.Common', 'replaceAll'), [a0, a1, a2]),
    ),
    fn(
      'repFirst',
      [strTy, strTy, strTy],
      strTy,
      app(qvar('Data.String.Common', 'replace'), [a0, a1, a2]),
    ),
    fn('joinW', [strTy, arrStrTy], strTy, app(qvar('Data.String.Common', 'joinWith'), [a0, a1])),
    fn('trimS', [strTy], strTy, app(qvar('Data.String.Common', 'trim'), [a0])),
    fn('lowerS', [strTy], strTy, app(qvar('Data.String.Common', 'toLower'), [a0])),
    fn('upperS', [strTy], strTy, app(qvar('Data.String.Common', 'toUpper'), [a0])),
    fn(
      'rxReplace',
      [anyTy, strTy, strTy],
      strTy,
      app(qvar('Data.String.Regex', 'replace'), [a0, a1, a2]),
    ),
  ]),
);

const php = printPhpFile(false)('')(file.arities)(file);
assert.match(php, /\\substr_count\(/, 'splitLen fuses to substr_count');
assert.match(php, /\\preg_replace\(/, 'Regex.replace inlines preg_replace');
assert.match(php, /\\mb_check_encoding\(/, 'CodePoints.take/length use ASCII fast path');
assert.match(php, /\\explode\(/, 'Common.split uses explode');
assert.match(php, /\\str_replace\(/, 'Common.replaceAll uses str_replace');
assert.match(php, /\\implode\(/, 'Common.joinWith uses implode');

const harness = `
  // Stub Data.String.CodePoints fallback (real phpurs functions accept over-application)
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
    'splitDynEmpty' => ($GLOBALS['Demo_splitDyn'])("")("ab"),
    'splitDynNonEmpty' => ($GLOBALS['Demo_splitDyn'])("aa")("aaa"),
    'splitLenOverlap3' => ($GLOBALS['Demo_splitLenStatic'])("aaa"),
    'splitLenOverlap4' => ($GLOBALS['Demo_splitLenStatic'])("aaaa"),
    'splitLenEmptyStr' => ($GLOBALS['Demo_splitLenStatic'])(""),
    'splitLenSepEmpty' => ($GLOBALS['Demo_splitLenEmpty'])("abc"),
    'splitLenSepEmpty0' => ($GLOBALS['Demo_splitLenEmpty'])(""),
    'splitLenDynEmpty' => ($GLOBALS['Demo_splitLenDyn'])("")("é"),
    'splitLenDynEmoji' => ($GLOBALS['Demo_splitLenDyn'])("🚀")("🚀a🚀b🚀"),
    'repAll' => ($GLOBALS['Demo_repAll'])("ab")("X")("ab1ab2ab"),
    'repFirst' => ($GLOBALS['Demo_repFirst'])("ab")("X")("ab1ab2ab"),
    'repFirstMiss' => ($GLOBALS['Demo_repFirst'])("zz")("X")("ab1ab2ab"),
    'joinW' => ($GLOBALS['Demo_joinW'])(",")(["a", "b", "c"]),
    'trimS' => ($GLOBALS['Demo_trimS'])("  hi\\t\\n "),
    'lowerS' => ($GLOBALS['Demo_lowerS'])("ÉÀABC"),
    'upperS' => ($GLOBALS['Demo_upperS'])("éàabc"),
    'rxOnce' => ($GLOBALS['Demo_rxReplace'])($rxOnce)("X")("hello1 world2"),
    'rxAll' => ($GLOBALS['Demo_rxReplace'])($rxAll)("X")("hello1 world2"),
  ];
  echo \\json_encode($out);
`;

const res = spawnSync('php', [], { input: withRuntime(php + '\n' + harness), encoding: 'utf8' });
assert.equal(res.status, 0, `php failed: ${res.stdout}${res.stderr}`);
const out = JSON.parse(res.stdout);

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
assert.deepEqual(out.splitDynEmpty, ['a', 'b']);
assert.deepEqual(out.splitDynNonEmpty, ['', 'a']);
assert.equal(out.splitLenOverlap3, 2);
assert.equal(out.splitLenOverlap4, 3);
assert.equal(out.splitLenEmptyStr, 1);
assert.equal(out.splitLenSepEmpty, 3);
assert.equal(out.splitLenSepEmpty0, 0);
assert.equal(out.splitLenDynEmpty, 2);
assert.equal(out.splitLenDynEmoji, 4);
assert.equal(out.repAll, 'X1X2X');
assert.equal(out.repFirst, 'X1ab2ab');
assert.equal(out.repFirstMiss, 'ab1ab2ab');
assert.equal(out.joinW, 'a,b,c');
assert.equal(out.trimS, 'hi');
assert.equal(out.lowerS, 'éàabc');
assert.equal(out.upperS, 'ÉÀABC');
assert.equal(out.rxOnce, 'X world2');
assert.equal(out.rxAll, 'X X');

console.log('string-intrinsics: CodePoints, Common, Regex.replace and count(split) fusion passed');
