// Regression tests for CodeGen intrinsics, lambda shadowing, uncurried functions,
// int32 multiply parity, Maybe deforestation (charToEnum / CodeUnits), and Printer
// fast currying wrappers.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  T,
  Just,
  Nothing,
  Tuple,
  q,
  v,
  loc,
  lit,
  litStr,
  app,
  uapp,
  abs,
  absNamed,
  prop,
  justVal0,
  add,
  subInt,
  mulInt,
  modInt,
  bandInt,
  eqChar,
  strAppend,
  boolAnd,
  isTag,
  codeUnitsStub,
  render,
  runPhp,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('CodeGen: inner lambda shadowing outer Let level never references outer slot', () => {
  // Outer Let binds level 1 (`v_1` -> `v_1_0`), inner Abs re-binds level 1 (`v_1`).
  const shadowed = new Tuple(
    'shadowed',
    abs(
      [0],
      new S.Let(
        new Just('v'),
        1,
        add(loc(0), lit(100)),
        add(loc(1, 'v'), app(absNamed('v', 1, add(loc(1, 'v'), lit(1))), [lit(5)])),
      ),
    ),
  );
  // Non-beta-reduced escaping lambda shadowing outer Let at same level.
  const escapingShadow = new Tuple(
    'escapingShadow',
    abs(
      [0],
      new S.Let(
        new Just('v'),
        1,
        add(loc(0), lit(100)),
        absNamed('v', 1, add(loc(1, 'v'), loc(0))),
      ),
    ),
  );
  const php = render([{ recursive: false, bindings: [shadowed, escapingShadow] }]);
  runPhp(
    php,
    `
if (\\Demo\\majDemo_shadowed(2) !== 108) throw new \\Exception('shadowed');
$fn = \\Demo\\majDemo_escapingmajShadow(10);
if ($fn(7) !== 17) throw new \\Exception('escapingShadow');
`,
  );
});

test('Intrinsics & Printer: Number, Enum, Lazy, STArray, UncurriedFn, and arity-4 fast currying', () => {
  const numChain = new Tuple(
    'numChain',
    abs(
      [0],
      app(v('floor', 'Data.Number'), [
        app(v('sqrt', 'Data.Number'), [
          app(v('abs', 'Data.Number'), [app(v('toNumber', 'Data.Int'), [loc(0)])]),
        ]),
      ]),
    ),
  );
  const charRound = new Tuple(
    'charRound',
    abs([0], app(v('toCharCode', 'Data.Enum'), [app(v('fromCharCode', 'Data.Enum'), [loc(0)])])),
  );
  const lazyVal = new Tuple(
    'lazyVal',
    abs(
      [0],
      new S.Let(
        new Just('lz'),
        1,
        app(v('defer', 'Data.Lazy'), [abs([2], add(loc(0), lit(5)))]),
        add(
          app(v('force', 'Data.Lazy'), [loc(1, 'lz')]),
          app(v('force', 'Data.Lazy'), [loc(1, 'lz')]),
        ),
      ),
    ),
  );
  const quad = new Tuple('quad', abs([0, 1, 2, 3], add(add(loc(0), loc(1)), add(loc(2), loc(3)))));
  const stPeekPoke = new Tuple(
    'stPeekPoke',
    abs(
      [0],
      new S.EffectDefer(
        new S.EffectBind(
          Nothing.value,
          1,
          new S.UncurriedEffectApp(v('pokeImpl', 'Data.Array.ST'), [lit(1), lit(99), loc(0)]),
          new S.EffectBind(
            Nothing.value,
            2,
            new S.UncurriedEffectApp(v('pushImpl', 'Data.Array.ST'), [lit(7), loc(0)]),
            new S.UncurriedEffectApp(v('peekImpl', 'Data.Array.ST'), [
              v('Just', 'Data.Maybe'),
              v('Nothing', 'Data.Maybe'),
              lit(1),
              loc(0),
            ]),
          ),
        ),
      ),
    ),
  );
  const fn5 = new Tuple(
    'fn5',
    new S.UncurriedAbs(
      [0, 1, 2, 3, 4].map((n) => new Tuple(new Just('a' + n), n)),
      add(add(loc(0, 'a0'), loc(1, 'a1')), add(loc(2, 'a2'), add(loc(3, 'a3'), loc(4, 'a4')))),
    ),
  );
  const mulSmall = new Tuple('mulSmall', abs([0], mulInt(loc(0), lit(13))));

  const php = render([
    {
      recursive: false,
      bindings: [numChain, charRound, lazyVal, quad, stPeekPoke, fn5, mulSmall],
    },
  ]);

  assert.match(
    php,
    /\\floor\(\\sqrt\(\\abs\(\\floatval\(/,
    'Data.Number & Int.toNumber lowered to C builtins',
  );
  assert.match(php, /new \\Data\\Lazy\\Phpurs_Lazy/, 'Data.Lazy.defer lowered directly');
  assert.match(php, /->force\(\)/, 'Data.Lazy.force lowered directly');
  assert.match(php, /if \(\$__num === 2\)/, 'arity-4 wrapper has fast 2-of-4 partial path');
  assert.match(php, /if \(\$__num === 3\)/, 'arity-4 wrapper has fast 3-of-4 partial path');
  assert.match(
    php,
    /\$GLOBALS\['Demo_mulSmall'\] = majDemo_mulmajSmall__phpurs_exact\(\.\.\.\);/,
    '1-arg non-callable global binds directly to exact function',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_nummajChain(-16) !== 4.0) throw new \\Exception('numChain');
if (\\Demo\\majDemo_charmajRound(65) !== 65 || \\Demo\\majDemo_charmajRound(0x03BB) !== 0x03BB) throw new \\Exception('charRound');
if (\\Demo\\majDemo_lazymajVal(10) !== 30) throw new \\Exception('lazyVal');
$q = $GLOBALS['Demo_quad'];
if ($q(1, 2, 3, 4) !== 10 || ($q(1, 2))(3, 4) !== 10 || (($q(1, 2))(3))(4) !== 10 || ($q(1, 2, 3))(4) !== 10) {
  throw new \\Exception('arity-4 fast currying');
}
$box = (object)['value' => [10, 20]];
$p = (\\Demo\\majDemo_stmajPeekmajPoke($box))();
if (!($p instanceof \\Data\\Maybe\\Data_Maybe_Just) || $p->value0 !== 99 || $box->value !== [10, 99, 7]) {
  throw new \\Exception('stPeekPoke');
}
if (\\Demo\\majDemo_fn5(1, 2, 3, 4, 5) !== 15) throw new \\Exception('fn5');
if (\\Demo\\majDemo_mulmajSmall(100) !== 1300) throw new \\Exception('mulSmall');
`,
  );
});

test('Intrinsics: bounded vs unbounded int32 multiply parity and charToEnum Maybe deforestation', () => {
  const toCharOrQ = new Tuple(
    'toCharOrQ',
    abs(
      [0],
      new S.Let(
        new Just('mc'),
        1,
        app(v('charToEnum', 'Data.Enum'), [loc(0)]),
        new S.Branch(
          [
            new S.Pair(isTag('Nothing', 'Data.Maybe', loc(1, 'mc')), litStr('?')),
            new S.Pair(isTag('Just', 'Data.Maybe', loc(1, 'mc')), justVal0(loc(1, 'mc'))),
          ],
          new S.Fail('unreachable'),
        ),
      ),
    ),
  );
  // Bounded int32 multiply (mod & bitand) avoids (float) cast; unbounded retains (float).
  const mulMod = new Tuple(
    'mulMod',
    abs([0, 1], mulInt(add(lit(1), modInt(loc(0), lit(3))), loc(1))),
  );
  const mulMask = new Tuple('mulMask', abs([0, 1], mulInt(bandInt(loc(0), lit(255)), loc(1))));
  const mulBig = new Tuple('mulBig', abs([0, 1], mulInt(loc(0), loc(1))));

  const php = render([{ recursive: false, bindings: [toCharOrQ, mulMod, mulMask, mulBig] }]);

  const toCharSec = php.slice(php.indexOf('// Demo_toCharOrQ'), php.indexOf('// Demo_mulMod'));
  assert.doesNotMatch(
    toCharSec,
    /new \\Data\\Maybe\\Data_Maybe_Just/,
    'charToEnum Maybe box eliminated',
  );
  const mulModSec = php.slice(php.indexOf('// Demo_mulMod'), php.indexOf('// Demo_mulBig'));
  assert.doesNotMatch(mulModSec, /\(float\)/, 'bounded mod/bitand multiply uses exact 64-bit int');
  const mulBigSec = php.slice(php.indexOf('// Demo_mulBig'));
  assert.match(mulBigSec, /\(float\)/, 'unbounded multiply keeps float64 parity');

  const enumStub = `
namespace Data\\Enum {
  function majData_majEnum_charmajTomajEnum__phpurs_exact($c) {
    if ($c < 0 || $c > 65535) return \\Data\\Maybe\\Data_Maybe_Nothing::$instance;
    return new \\Data\\Maybe\\Data_Maybe_Just(\\mb_chr($c, 'UTF-8'));
  }
}
`;
  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_tomajCharmajOrmajQ(65) !== 'A') throw new \\Exception('charToEnum ASCII');
if (\\Demo\\majDemo_tomajCharmajOrmajQ(233) !== "\\xC3\\xA9") throw new \\Exception('charToEnum Unicode');
if (\\Demo\\majDemo_tomajCharmajOrmajQ(-1) !== '?' || \\Demo\\majDemo_tomajCharmajOrmajQ(70000) !== '?') {
  throw new \\Exception('charToEnum out-of-range');
}
if (\\Demo\\majDemo_mulmajMod(-2, 1000000) !== 2000000) throw new \\Exception('mulMod negative (Euclidean mod -2 3 == 1)');
if (\\Demo\\majDemo_mulmajMod(2, 0x40000000) !== -1073741824) throw new \\Exception('mulMod wrap32');
if (\\Demo\\majDemo_mulmajMask(0x10ff, 100) !== 25500) throw new \\Exception('mulMask');
// Exact JS Int Semiring (float64 multiply then | 0) parity when product exceeds 2^53:
// In JS: (1000000007 * 1000000009) | 0 === 1628479488 (differs from 64-bit integer low32 -2046103693)
$p = \\Demo\\majDemo_mulmajBig(1000000007, 1000000009);
if ($p !== 1628479488) throw new \\Exception('mulBig parity: ' . $p);
// In JS IEEE-754 float64, (0x7fffffff * 0x7fffffff) | 0 === 0 (exact 64-bit int would give 1)
if (\\Demo\\majDemo_mulmajBig(0x7fffffff, 0x7fffffff) !== 0) throw new \\Exception('mulBig JS float64 parity');
`,
    enumStub,
  );
});

test('Intrinsics: CodeUnits uncons, charAt, and indexOf Maybe deforestation', () => {
  // CodeUnits.uncons immediate match deforestation.
  const unconsFirst = new Tuple(
    'unconsFirst',
    abs(
      [0],
      new S.Let(
        new Just('u'),
        1,
        app(v('uncons', 'Data.String.CodeUnits'), [loc(0)]),
        new S.Branch(
          [
            new S.Pair(isTag('Nothing', 'Data.Maybe', loc(1, 'u')), litStr('EMPTY')),
            new S.Pair(
              isTag('Just', 'Data.Maybe', loc(1, 'u')),
              strAppend(
                prop(justVal0(loc(1, 'u')), 'head'),
                strAppend(litStr(':'), prop(justVal0(loc(1, 'u')), 'tail')),
              ),
            ),
          ],
          new S.Fail('unreachable'),
        ),
      ),
    ),
  );
  // CodeUnits.charAt & indexOf nullable-Maybe deforestation.
  const isStarAt = new Tuple(
    'isStarAt',
    abs(
      [0, 1],
      new S.Let(
        new Just('mc'),
        2,
        app(v('charAt', 'Data.String.CodeUnits'), [loc(1), loc(0)]),
        new S.Branch(
          [
            new S.Pair(
              boolAnd(
                isTag('Just', 'Data.Maybe', loc(2, 'mc')),
                eqChar(justVal0(loc(2, 'mc')), litStr('*')),
              ),
              lit(1),
            ),
          ],
          lit(0),
        ),
      ),
    ),
  );
  const findIdx = new Tuple(
    'findIdx',
    abs(
      [0, 1],
      new S.Let(
        new Just('mi'),
        2,
        app(v('indexOf', 'Data.String.CodeUnits'), [loc(0), loc(1)]),
        new S.Branch(
          [new S.Pair(isTag('Just', 'Data.Maybe', loc(2, 'mi')), justVal0(loc(2, 'mi')))],
          lit(-1),
        ),
      ),
    ),
  );

  const php = render([{ recursive: false, bindings: [unconsFirst, isStarAt, findIdx] }]);

  assert.doesNotMatch(
    php.slice(php.indexOf('// Demo_isStarAt')),
    /new \\Data\\Maybe\\Data_Maybe_Just/,
    'charAt & indexOf Maybe boxes eliminated',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_unconsmajFirst('') !== 'EMPTY') throw new \\Exception('uncons empty');
if (\\Demo\\majDemo_unconsmajFirst('abc') !== 'a:bc') throw new \\Exception('uncons ascii');
if (\\Demo\\majDemo_unconsmajFirst("\\xC3\\xA9z") !== "\\xC3\\xA9:z") throw new \\Exception('uncons utf8');
if (\\Demo\\majDemo_ismajStarmajAt('a*c', 1) !== 1 || \\Demo\\majDemo_ismajStarmajAt('a*c', 0) !== 0 || \\Demo\\majDemo_ismajStarmajAt('a*c', 9) !== 0) {
  throw new \\Exception('isStarAt');
}
if (\\Demo\\majDemo_findmajIdx('bc', 'abcd') !== 1 || \\Demo\\majDemo_findmajIdx('zz', 'abcd') !== -1) {
  throw new \\Exception('findIdx');
}
`,
    codeUnitsStub,
  );
});

test('Printer: non-callable local ADTs omit over-application and single-return closures omit goto __end', () => {
  const boxAdt = new T.ADT('Demo.Box', ['Demo', 'Box'], [new T.TypeVar('a')]);
  const dataDecls = [
    { name: 'Box', vars: ['a'], constructors: [{ name: 'Box', fields: [new T.TypeVar('a')] }] },
  ];
  const polyBox = new Tuple(
    'polyBox',
    new S.Typed(
      new T.ForAll(['a'], new T.Func([new T.TypeVar('a')], boxAdt)),
      abs(
        [0],
        new S.CtorSaturated(q('Box', 'Demo'), T.ProductType.value, 'Box', 'Box', [
          new Tuple('value0', loc(0)),
        ]),
      ),
    ),
  );
  const polyId = new Tuple('polyId', abs([0], abs([1], loc(1))));
  const php = render([{ recursive: false, bindings: [polyBox, polyId] }], {
    dataDecls,
  });

  const boxBlock = php.slice(php.indexOf('// Demo_polyBox'), php.indexOf('// Demo_polyId'));
  assert.doesNotMatch(boxBlock, /array_slice/, 'local data ADT return omits over-application');
  const idBlock = php.slice(php.indexOf('// Demo_polyId'));
  assert.doesNotMatch(idBlock, /goto __end/, 'single-return closure omits dead goto __end');

  runPhpWithStubs(
    php,
    `
$b = \\Demo\\majDemo_polymajBox(42);
if ($b->value0 !== 42) throw new \\Exception('polyBox');
if ((\\Demo\\majDemo_polymajId(1))(99) !== 99) throw new \\Exception('polyId');
`,
  );
});

test('Intrinsics: bounded bitmask/imul omits int32 shifts and Semiring.intAdd emits guarded fast path', () => {
  const maskAndMul = new Tuple(
    'maskAndMul',
    abs(
      [0],
      new S.PrimOp(
        new S.Op2(
          new S.OpIntNum(S.OpMultiply.value),
          new S.PrimOp(new S.Op2(S.OpIntBitAnd.value, loc(0), lit(255))),
          lit(100),
        ),
      ),
    ),
  );
  const fastAdd = new Tuple(
    'fastAdd',
    abs([0, 1], app(v('intAdd', 'Data.Semiring'), [loc(0), loc(1)])),
  );
  const php = render([{ recursive: false, bindings: [maskAndMul, fastAdd] }]);

  const maskBlock = php.slice(php.indexOf('// Demo_maskAndMul'), php.indexOf('// Demo_fastAdd'));
  assert.doesNotMatch(
    maskBlock,
    /<< 32/,
    'non-neg 31-bit mask and bounded product omit int32 shifts',
  );
  const addBlock = php.slice(php.indexOf('// Demo_fastAdd'));
  assert.match(addBlock, /\\is_int\(/, 'Data.Semiring.intAdd emits guarded inline fast path');

  const semiringStub = `
namespace Data\\Semiring {
  function majData_majSemiring_intmajAdd__phpurs_exact(int $a, $b): int {
    return \\is_int($a + $b) ? (($a + $b) << 32) >> 32 : $a + $b;
  }
}
`;
  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_maskmajAndmajMul(0x10ff) !== 25500) throw new \\Exception('maskAndMul');
if (\\Demo\\majDemo_fastmajAdd(10, 32) !== 42) throw new \\Exception('fastAdd');
if (\\Demo\\majDemo_fastmajAdd(2147483647, 1) !== -2147483648) throw new \\Exception('fastAdd int32 wrap fallback');
$threw = false;
try { \\Demo\\majDemo_fastmajAdd(PHP_INT_MAX, 1); } catch (\\TypeError $e) { $threw = true; }
if (!$threw) throw new \\Exception('fastAdd overflow fallback');
`,
    semiringStub,
  );
});

test('Operators & Printer: 32-bit Int wraparound, Euclidean div/mod, IEEE-754 fdiv, and -0.0 literal', () => {
  const negInt = new Tuple(
    'negInt',
    abs([0], new S.PrimOp(new S.Op1(S.OpIntNegate.value, loc(0)))),
  );
  const addWrap = new Tuple('addWrap', abs([0, 1], add(loc(0), loc(1))));
  const subWrap = new Tuple(
    'subWrap',
    abs([0, 1], new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpSubtract.value), loc(0), loc(1)))),
  );
  const divInt = new Tuple(
    'divInt',
    abs([0, 1], new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpDivide.value), loc(0), loc(1)))),
  );
  const modDyn = new Tuple('modDyn', abs([0, 1], modInt(loc(0), loc(1))));
  const modConstPow2 = new Tuple('modConstPow2', abs([0], modInt(loc(0), lit(4))));
  const modConstOdd = new Tuple('modConstOdd', abs([0], modInt(loc(0), lit(3))));
  const divNum = new Tuple(
    'divNum',
    abs([0, 1], new S.PrimOp(new S.Op2(new S.OpNumberNum(S.OpDivide.value), loc(0), loc(1)))),
  );
  const negZeroLit = new Tuple('negZeroLit', new S.Lit(new T.LitNumber(-0.0)));
  const posZeroLit = new Tuple('posZeroLit', new S.Lit(new T.LitNumber(0.0)));
  const sumIntArr = new Tuple(
    'sumIntArr',
    abs(
      [0],
      app(v('foldlArray', 'Data.Foldable'), [abs([1, 2], add(loc(1), loc(2))), lit(0), loc(0)]),
    ),
  );
  const sumNegZeroArr = new Tuple(
    'sumNegZeroArr',
    abs(
      [0],
      app(v('foldlArray', 'Data.Foldable'), [
        abs([1, 2], new S.PrimOp(new S.Op2(new S.OpNumberNum(S.OpAdd.value), loc(1), loc(2)))),
        new S.Lit(new T.LitNumber(-0.0)),
        loc(0),
      ]),
    ),
  );

  const php = render([
    {
      recursive: false,
      bindings: [
        negInt,
        addWrap,
        subWrap,
        divInt,
        modDyn,
        modConstPow2,
        modConstOdd,
        divNum,
        negZeroLit,
        posZeroLit,
        sumIntArr,
        sumNegZeroArr,
      ],
    },
  ]);

  assert.match(php, /\\fdiv\(/, 'OpNumberNum OpDivide emits PHP \\fdiv');
  assert.match(php, /\\phpurs_int_div\(/, 'OpIntNum OpDivide emits \\phpurs_int_div');
  assert.match(php, /\\phpurs_int_mod\(/, 'dynamic OpIntNum OpMod emits \\phpurs_int_mod');
  assert.match(php, /Demo_negZeroLit'\] = -0\.0;/, '-0.0 literal preserves negative sign');
  assert.match(php, /Demo_posZeroLit'\] = 0\.0;/, '+0.0 literal prints 0.0');

  runPhpWithStubs(
    php,
    `
// 32-bit Int wraparound (never overflows to 64-bit int or float)
if (\\Demo\\majDemo_negmajInt(-2147483648) !== -2147483648) throw new \\Exception('negInt bottom');
if (\\Demo\\majDemo_negmajInt(42) !== -42) throw new \\Exception('negInt 42');
if (\\Demo\\majDemo_addmajWrap(2147483647, 1) !== -2147483648) throw new \\Exception('addWrap max+1');
if (\\Demo\\majDemo_submajWrap(-2147483648, 1) !== 2147483647) throw new \\Exception('subWrap min-1');
$x = 1;
for ($k = 0; $k < 63; $k++) { $x = \\Demo\\majDemo_addmajWrap($x, $x); }
if ($x !== 0 || !\\is_int($x)) throw new \\Exception('dblAdd 63 wrap');
if (\\Demo\\majDemo_summajIntmajArr([2147483647, 1]) !== -2147483648) throw new \\Exception('array_sum int32 wrap');

// Euclidean div and mod across all 4 quadrants + zero divisor + INT32_MIN
if (\\Demo\\majDemo_divmajInt(7, 0) !== 0 || \\Demo\\majDemo_modmajDyn(7, 0) !== 0) throw new \\Exception('div/mod 0');
$quads = [
  [7, 3, 2, 1],
  [7, -3, -2, 1],
  [-7, 3, -3, 2],
  [-7, -3, 3, 2],
  [-6, 3, -2, 0],
  [-6, -3, 2, 0],
  [-2147483648, 2147483647, -2, 2147483646],
  [2147483647, -2147483648, 0, 2147483647],
  [-2147483648, -1, -2147483648, 0],
];
foreach ($quads as [$a, $b, $q, $m]) {
  if (\\Demo\\majDemo_divmajInt($a, $b) !== $q) throw new \\Exception("div $a $b");
  if (\\Demo\\majDemo_modmajDyn($a, $b) !== $m) throw new \\Exception("mod $a $b");
}
if (\\Demo\\majDemo_modmajConstmajPow2(-7) !== 1 || \\Demo\\majDemo_modmajConstmajPow2(-4) !== 0) throw new \\Exception('modPow2');
if (\\Demo\\majDemo_modmajConstmajOdd(-7) !== 2 || \\Demo\\majDemo_modmajConstmajOdd(-6) !== 0) throw new \\Exception('modOdd');

// IEEE-754 float division by +/-0.0 and -0.0 literal sign preservation
if (\\Demo\\majDemo_divmajNum(1.0, 0.0) !== \\INF) throw new \\Exception('fdiv +inf');
if (\\Demo\\majDemo_divmajNum(1.0, -0.0) !== -\\INF) throw new \\Exception('fdiv -inf');
if (!\\is_nan(\\Demo\\majDemo_divmajNum(0.0, 0.0))) throw new \\Exception('fdiv nan');
$nz = $GLOBALS['Demo_negZeroLit'];
$pz = $GLOBALS['Demo_posZeroLit'];
if (!($nz === 0.0 && \\atan2($nz, -1.0) < 0.0)) throw new \\Exception('negZeroLit sign');
if (!($pz === 0.0 && !(\\atan2($pz, -1.0) < 0.0))) throw new \\Exception('posZeroLit sign');
$snz = \\Demo\\majDemo_summajNegmajZeromajArr([-0.0]);
if (!($snz === 0.0 && \\atan2($snz, -1.0) < 0.0)) throw new \\Exception('foldl (-0.0) sign');
`,
  );
});

test('Intrinsics & Operators: Data.Int.{rem,quot}, replicateImpl, sliceImpl, and redundant Int32 wrap algebra', () => {
  const bitAnd = (a, b) => new S.PrimOp(new S.Op2(S.OpIntBitAnd.value, a, b));
  const bitOr = (a, b) => new S.PrimOp(new S.Op2(S.OpIntBitOr.value, a, b));
  const bitXor = (a, b) => new S.PrimOp(new S.Op2(S.OpIntBitXor.value, a, b));
  const bitShl = (a, b) => new S.PrimOp(new S.Op2(S.OpIntBitShiftLeft.value, a, b));
  const bitZshr = (a, b) => new S.PrimOp(new S.Op2(S.OpIntBitZeroFillShiftRight.value, a, b));

  const remDyn = new Tuple('remDyn', abs([0, 1], app(v('rem', 'Data.Int'), [loc(0), loc(1)])));
  const remConst = new Tuple('remConst', abs([0], app(v('rem', 'Data.Int'), [loc(0), lit(7)])));
  const quotDyn = new Tuple('quotDyn', abs([0, 1], app(v('quot', 'Data.Int'), [loc(0), loc(1)])));
  const quotNeg1 = new Tuple('quotNeg1', abs([0], app(v('quot', 'Data.Int'), [loc(0), lit(-1)])));
  const repDyn = new Tuple(
    'repDyn',
    abs([0, 1], uapp(v('replicateImpl', 'Data.Array'), [loc(0), loc(1)])),
  );
  const sliceDyn = new Tuple(
    'sliceDyn',
    abs([0, 1, 2], uapp(v('sliceImpl', 'Data.Array'), [loc(0), loc(1), loc(2)])),
  );
  const hashStep = new Tuple(
    'hashStep',
    abs([0, 1], bitAnd(bitXor(bitShl(loc(0), lit(5)), loc(1)), lit(32767))),
  );
  const utf8Byte = new Tuple(
    'utf8Byte',
    abs([0], bitOr(lit(128), bitAnd(bitZshr(loc(0), lit(6)), lit(63)))),
  );
  const bitMask = new Tuple(
    'bitMask',
    abs([0, 1], bitAnd(loc(0), bitShl(lit(1), subInt(loc(1), lit(26))))),
  );

  const php = render([
    {
      recursive: false,
      bindings: [
        remDyn,
        remConst,
        quotDyn,
        quotNeg1,
        repDyn,
        sliceDyn,
        hashStep,
        utf8Byte,
        bitMask,
      ],
    },
  ]);

  assert.doesNotMatch(php, /Data_Int_(rem|quot)/, 'rem and quot lowered directly');
  assert.doesNotMatch(
    php,
    /Data_Array_(replicate|slice)Impl/,
    'replicateImpl and sliceImpl lowered directly',
  );
  const hashSec = php.slice(
    php.indexOf('function majDemo_hashmajStep__phpurs_exact('),
    php.indexOf('function majDemo_hashmajStep('),
  );
  assert.doesNotMatch(hashSec, /<< 32/, 'hashStep strips all redundant Int32 wraps under & 32767');
  const utf8Sec = php.slice(
    php.indexOf('function majDemo_utf8majByte__phpurs_exact('),
    php.indexOf('function majDemo_utf8majByte('),
  );
  assert.doesNotMatch(
    utf8Sec,
    /<< 32/,
    'utf8Byte omits outer wrap when both | operands are known Int32',
  );

  runPhp(
    php,
    `
// rem / quot edge cases incl. 0 divisor and INT32_MIN / -1 wrap
if (\\Demo\\majDemo_remmajDyn(7, 0) !== 0 || \\Demo\\majDemo_quotmajDyn(7, 0) !== 0) throw new \\Exception('div0');
if (\\Demo\\majDemo_remmajDyn(-7, 3) !== -1 || \\Demo\\majDemo_remmajDyn(7, -3) !== 1) throw new \\Exception('rem sign');
if (\\Demo\\majDemo_remmajConst(-23) !== -2) throw new \\Exception('remConst');
if (\\Demo\\majDemo_quotmajDyn(-7, 3) !== -2 || \\Demo\\majDemo_quotmajDyn(7, -3) !== -2) throw new \\Exception('quot sign');
if (\\Demo\\majDemo_quotmajDyn(-2147483648, -1) !== -2147483648) throw new \\Exception('quot min/-1');
if (\\Demo\\majDemo_quotmajNeg1(-2147483648) !== -2147483648) throw new \\Exception('quotNeg1 min');

// replicateImpl multi-type & edge cases
if (\\Demo\\majDemo_repmajDyn(0, 'x') !== [] || \\Demo\\majDemo_repmajDyn(-3, 1) !== []) throw new \\Exception('rep<=0');
if (\\Demo\\majDemo_repmajDyn(3, 'a') !== ['a', 'a', 'a']) throw new \\Exception('rep str');
$rNum = \\Demo\\majDemo_repmajDyn(2, -0.0);
if (count($rNum) !== 2 || !($rNum[0] === 0.0 && \\atan2($rNum[0], -1.0) < 0.0)) throw new \\Exception('rep -0.0');

// sliceImpl clamping, negatives, empty, multi-type
$arr = ['a', 'b', 'c', 'd'];
if (\\Demo\\majDemo_slicemajDyn(1, 3, $arr) !== ['b', 'c']) throw new \\Exception('slice mid');
if (\\Demo\\majDemo_slicemajDyn(-2, -1, $arr) !== ['c']) throw new \\Exception('slice neg');
if (\\Demo\\majDemo_slicemajDyn(-99, 99, $arr) !== $arr) throw new \\Exception('slice clamp');
if (\\Demo\\majDemo_slicemajDyn(3, 1, $arr) !== [] || \\Demo\\majDemo_slicemajDyn(0, 2, []) !== []) throw new \\Exception('slice empty');

// Bitwise algebra parity at boundary values
$h = \\Demo\\majDemo_hashmajStep(0x7fffffff, 0x12345678);
$hRef = (((((0x7fffffff << 5) << 32) >> 32) ^ 0x12345678) & 32767);
if ($h !== $hRef) throw new \\Exception("hashStep: $h vs $hRef");
if (\\Demo\\majDemo_utf8majByte(0x1f680) !== (128 | ((0x1f680 >> 6) & 63))) throw new \\Exception('utf8Byte');
if (\\Demo\\majDemo_bitmajMask(-2147483648, 57) !== -2147483648) throw new \\Exception('bitMask bit31');
`,
  );
});
