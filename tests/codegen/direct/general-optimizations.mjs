// Generalized regression tests for Simplify, HoistCafs, EffectLoops,
// curried native FFI arities, multi-arg closure ABI, and lambda shadowing.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Just, Nothing } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { empty as emptyMap, fromFoldable } from '../../../output/Data.Map/index.js';
import { empty as emptySet } from '../../../output/Data.Set/index.js';
import { foldableArray } from '../../../output/Data.Foldable/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { genForeignModule } from '../../../output/Phpurs.GenNativeForeign/index.js';
import { optimize as hoistCafs } from '../../../output/Phpurs.HoistCafs/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const int = T.Int.value;
const bool = T.Boolean.value;
const any = T.Any.value;
const q = (n, m = 'Demo') => new T.Qualified(new Just(m), n);
const v = (n, m = 'Demo') => new S.Var(q(n, m));
const loc = (lvl, name = 'x' + lvl) => new S.Local(new Just(name), lvl);
const lit = (n) => new S.Lit(new T.LitInt(n));
const app = (fn, args) => new S.App(fn, args);
const uapp = (fn, args) => new S.UncurriedApp(fn, args);
const abs = (ns, body) =>
  new S.Abs(
    ns.map((n) => new Tuple(new Just('x' + n), n)),
    body,
  );
const add = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpAdd.value), a, b));
const lt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpLt.value), a, b));
const isTag = (tag, mod, e) => new S.PrimOp(new S.Op1(new S.OpIsTag(q(tag, mod)), e));
const ctor = (tag, mod, args) =>
  new S.CtorSaturated(
    q(tag, mod),
    T.SumType.value,
    'Step',
    tag,
    args.map((e, i) => new Tuple('value' + i, e)),
  );
const rec = (entries) => new S.Lit(new T.LitRecord(entries.map(([k, val]) => new T.Prop(k, val))));
const prop = (e, k) => new S.Accessor(e, new S.GetProp(k));
const fld = (e, i) =>
  new S.Accessor(e, new S.GetCtorField(q('Tag', 'Demo'), 'Data', 'Product', 'Tag', i));

function makeModule(bindings) {
  return {
    name: 'Demo',
    bindings,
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
  };
}

function render(bindings) {
  const file = translate([])(makeModule(bindings));
  return printPhpFile(false)('')(file.arities)(file);
}

function runPhp(php, checks) {
  const res = spawnSync('php', ['-d', 'xdebug.mode=off', '-d', 'opcache.enable_cli=0'], {
    input: withRuntime(php + '\n' + checks + '\necho "OK\\n";'),
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.equal(res.stdout, 'OK\n');
  assert.equal(res.stderr, '');
}

test('Simplify: Branch-App commutation, Ord deforestation, record scalar replacement, composeImpl', () => {
  const branchApp = new Tuple(
    'branchApp',
    abs(
      [0],
      app(
        new S.Branch(
          [new S.Pair(lt(loc(0), lit(0)), abs([1], add(loc(1), lit(10))))],
          abs([1], add(loc(1), lit(20))),
        ),
        [loc(0)],
      ),
    ),
  );
  const ordDeforest = new Tuple(
    'ordDeforest',
    abs(
      [0, 1],
      isTag('LT', 'Data.Ordering', app(prop(v('ordInt', 'Data.Ord'), 'compare'), [loc(0), loc(1)])),
    ),
  );
  const recordElim = new Tuple(
    'recordElim',
    abs(
      [0],
      new S.Let(
        new Just('r'),
        1,
        rec([
          ['a', add(loc(0), lit(1))],
          ['b', add(loc(0), lit(2))],
        ]),
        add(prop(loc(1, 'r'), 'a'), prop(loc(1, 'r'), 'b')),
      ),
    ),
  );
  const composeBeta = new Tuple(
    'composeBeta',
    abs(
      [0],
      app(v('composeImpl', 'Control.Semigroupoid'), [
        abs([1], add(loc(1), lit(5))),
        abs([2], add(loc(2), lit(7))),
        loc(0),
      ]),
    ),
  );

  const php = render([
    { recursive: false, bindings: [branchApp, ordDeforest, recordElim, composeBeta] },
  ]);
  assert.doesNotMatch(php, /Data_Ord_ordInt/, 'ordInt.compare + isTag LT deforested to <');
  assert.doesNotMatch(php, /composeImpl/, 'saturated composeImpl reduced and beta-inlined');
  assert.doesNotMatch(php, /\(object\)\["a" =>/, 'non-escaping record Let scalar-replaced');
  assert.match(php, /\(\$x0_0 < \$x1_1\)/, 'native < emitted');

  runPhp(
    php,
    `
if (\\Demo\\majDemo_branchmajApp(-3) !== 7 || \\Demo\\majDemo_branchmajApp(4) !== 24) throw new \\Exception('branchApp');
if (\\Demo\\majDemo_ordmajDeforest(1, 2) !== true || \\Demo\\majDemo_ordmajDeforest(2, 2) !== false) throw new \\Exception('ordDeforest');
if (\\Demo\\majDemo_recordmajElim(10) !== 23) throw new \\Exception('recordElim');
if (\\Demo\\majDemo_composemajBeta(3) !== 15) throw new \\Exception('composeBeta');
`,
  );
});

test('CodeGen: inner lambda shadowing outer Let level never references outer slot', () => {
  const absNamed = (name, lvl, body) => new S.Abs([new Tuple(new Just(name), lvl)], body);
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
  // Also test non-beta-reduced escaping lambda shadowing outer Let at same level.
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

test('EffectLoops: direct Effect.forE and un-inlined monadRecEffect.tailRecM lower to native loops', () => {
  const sumForE = new Tuple(
    'sumForE',
    abs(
      [0],
      new S.EffectDefer(
        new S.EffectBind(
          new Just('acc'),
          1,
          new S.PrimEffect(new S.EffectRefNew(lit(0))),
          new S.EffectBind(
            Nothing.value,
            2,
            uapp(v('forE', 'Effect'), [
              lit(0),
              loc(0),
              abs(
                [3],
                new S.EffectDefer(
                  new S.EffectBind(
                    new Just('cur'),
                    4,
                    new S.PrimEffect(new S.EffectRefRead(loc(1, 'acc'))),
                    new S.PrimEffect(
                      new S.EffectRefWrite(loc(1, 'acc'), add(loc(4, 'cur'), loc(3))),
                    ),
                  ),
                ),
              ),
            ]),
            new S.PrimEffect(new S.EffectRefRead(loc(1, 'acc'))),
          ),
        ),
      ),
    ),
  );

  const sumTailRecM = new Tuple(
    'sumTailRecM',
    abs(
      [0],
      app(prop(v('monadRecEffect', 'Control.Monad.Rec.Class'), 'tailRecM'), [
        abs(
          [1],
          new S.EffectDefer(
            new S.Branch(
              [
                new S.Pair(
                  lt(loc(1), loc(0)),
                  new S.EffectPure(ctor('Loop', 'Control.Monad.Rec.Class', [add(loc(1), lit(1))])),
                ),
              ],
              new S.EffectPure(ctor('Done', 'Control.Monad.Rec.Class', [loc(1)])),
            ),
          ),
        ),
        lit(0),
      ]),
    ),
  );

  const php = render([{ recursive: false, bindings: [sumForE, sumTailRecM] }]);
  assert.match(php, /while \(/, 'forE lowers to a native while loop');
  assert.match(php, /goto tco_eff_loop_/, 'tailRecM lowers to an allocation-free goto loop');
  assert.doesNotMatch(
    php,
    /Control_Monad_Rec_Class_monadRecEffect/,
    'monadRecEffect call eliminated',
  );
  runPhp(
    php,
    `
$r1 = (\\Demo\\majDemo_summajFormajE(10))();
if ($r1 !== 45) throw new \\Exception("sumForE: $r1");
$r2 = (\\Demo\\majDemo_summajTailmajRecmajM(1000))();
if ($r2 !== 1000) throw new \\Exception("sumTailRecM: $r2");
`,
  );
});

test('HoistCafs: hoists closed dictionary prefix in value functions and skips 0-arg Effect thunks', () => {
  const dictCall = new Tuple(
    'dictCall',
    abs(
      [0],
      app(prop(v('traversableDict', 'Demo'), 'traverse'), [
        v('applicativeDict', 'Demo'),
        v('stepFn', 'Demo'),
        loc(0),
      ]),
    ),
  );
  const effectThunk = new Tuple(
    'effectThunk',
    new S.EffectDefer(
      new S.EffectPure(
        app(prop(v('traversableDict', 'Demo'), 'traverse'), [
          v('applicativeDict', 'Demo'),
          v('stepFn', 'Demo'),
          lit(1),
        ]),
      ),
    ),
  );
  const php = render([{ recursive: false, bindings: [dictCall, effectThunk] }]);
  const dictSection = php.slice(
    php.indexOf('// Demo_dictCall'),
    php.indexOf('// Demo_effectThunk'),
  );
  const effSection = php.slice(php.indexOf('// Demo_effectThunk'));
  assert.match(
    dictSection,
    /static \$__phpurs_caf_0 = null;/,
    'value function hoists closed dict specialization',
  );
  assert.doesNotMatch(
    effSection,
    /static \$__phpurs_caf_/,
    '0-arg Effect thunk is never static-hoisted',
  );

  runPhp(
    php,
    `
$initCount = 0;
$GLOBALS['Demo_applicativeDict'] = (object)['tag' => 'app'];
$GLOBALS['Demo_stepFn'] = fn($x) => $x * 2;
$GLOBALS['Demo_traversableDict'] = (object)[
  'traverse' => function($dict) use (&$initCount) {
    ++$initCount;
    return function($f, $x = null) {
      if (\\func_num_args() < 2) return fn($x) => $f($x);
      return $f($x);
    };
  },
];
if (\\Demo\\majDemo_dictmajCall(3) !== 6 || \\Demo\\majDemo_dictmajCall(4) !== 8 || $initCount !== 1) {
  throw new \\Exception("CAF init count=$initCount");
}
($GLOBALS['Demo_effectThunk'])();
($GLOBALS['Demo_effectThunk'])();
if ($initCount !== 3) throw new \\Exception("Effect thunk unexpectedly cached: $initCount");
`,
  );
});

test('GenNativeForeign: curried PHP FFI arity & fast partial application without curry_fallback', () => {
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

const eqInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpEq.value), a, b));
const gtInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpGt.value), a, b));
const subInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpSubtract.value), a, b));
const mulInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpMultiply.value), a, b));
const litStr = (s) => new S.Lit(new T.LitString(s));
const litNum = (n) => new S.Lit(new T.LitNumber(n));

const stdAdtStubs = `
namespace Data\\Maybe {
  if (!class_exists(__NAMESPACE__ . '\\\\Data_Maybe_Just')) {
    final class Data_Maybe_Just { public const TAG = 'Just'; public function __construct(public $value0) {} }
    final class Data_Maybe_Nothing { public const TAG = 'Nothing'; public static $instance; }
    Data_Maybe_Nothing::$instance = new Data_Maybe_Nothing();
  }
}
namespace Data\\Either {
  if (!class_exists(__NAMESPACE__ . '\\\\Data_Either_Left')) {
    final class Data_Either_Left { public const TAG = 'Left'; public function __construct(public $value0) {} }
    final class Data_Either_Right { public const TAG = 'Right'; public function __construct(public $value0) {} }
  }
}
namespace Data\\Tuple {
  if (!class_exists(__NAMESPACE__ . '\\\\Data_Tuple_Tuple')) {
    final class Data_Tuple_Tuple { public const TAG = 'Tuple'; public function __construct(public $value0, public $value1) {} }
  }
}
namespace Data\\List\\Types {
  if (!class_exists(__NAMESPACE__ . '\\\\Data_List_Types_Cons')) {
    final class Data_List_Types_Cons { public const TAG = 'Cons'; public function __construct(public $value0, public $value1) {} }
    final class Data_List_Types_Nil { public const TAG = 'Nil'; public static $instance; }
    Data_List_Types_Nil::$instance = new Data_List_Types_Nil();
  }
}
namespace Data\\Lazy {
  if (!class_exists(__NAMESPACE__ . '\\\\Phpurs_Lazy')) {
    final class Phpurs_Lazy {
      public bool $done = false;
      public $v = null;
      public $f;
      public function __construct($f) { $this->f = $f; }
      public function force() {
        if (!$this->done) { $fn = $this->f; $this->f = null; $this->v = $fn(null); $this->done = true; }
        return $this->v;
      }
    }
  }
}
namespace Data\\Enum {
  if (!function_exists(__NAMESPACE__ . '\\\\majData_majEnum_frommajCharmajCode__phpurs_exact')) {
    function majData_majEnum_frommajCharmajCode__phpurs_exact($c) { return \\mb_chr($c, 'UTF-8'); }
    function majData_majEnum_tomajCharmajCode__phpurs_exact($s) { return \\mb_ord($s, 'UTF-8'); }
  }
}
namespace {
`;

function runPhpWithStubs(php, checks) {
  const body = php.replace(/^<\?php\s*/, '');
  const wrapped =
    '<?php\n' +
    stdAdtStubs +
    '\n}\n' +
    body.replace(/^namespace Demo;/m, 'namespace Demo {') +
    '\n}\nnamespace {\n' +
    checks +
    '\necho "OK\\n";\n}';
  const res = spawnSync('php', ['-d', 'xdebug.mode=off', '-d', 'opcache.enable_cli=0'], {
    input: withRuntime(wrapped),
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.equal(res.stdout, 'OK\n');
  assert.equal(res.stderr, '');
}

test('PureLoops: tailRec & tailRecM (Either/Maybe) with parallel record scalarization & escape fallback', () => {
  // Fibonacci with cross-field parallel update { n: s.n - 1, a: s.b, b: s.a + s.b }
  const fibRec = new Tuple(
    'fibRec',
    abs(
      [0],
      app(v('tailRec', 'Control.Monad.Rec.Class'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(
                eqInt(prop(loc(1), 'n'), lit(0)),
                ctor('Done', 'Control.Monad.Rec.Class', [prop(loc(1), 'a')]),
              ),
            ],
            ctor('Loop', 'Control.Monad.Rec.Class', [
              rec([
                ['n', subInt(prop(loc(1), 'n'), lit(1))],
                ['a', prop(loc(1), 'b')],
                ['b', add(prop(loc(1), 'a'), prop(loc(1), 'b'))],
              ]),
            ]),
          ),
        ),
        rec([
          ['n', loc(0)],
          ['a', lit(0)],
          ['b', lit(1)],
        ]),
      ]),
    ),
  );

  // monadRecEither.tailRecM with early Left exit and Right(Done)
  const eitherRec = new Tuple(
    'eitherRec',
    abs(
      [0],
      app(prop(v('monadRecEither', 'Control.Monad.Rec.Class'), 'tailRecM'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(
                lt(prop(loc(1), 'i'), lit(0)),
                ctor('Left', 'Data.Either', [litStr('neg')]),
              ),
              new S.Pair(
                eqInt(prop(loc(1), 'i'), lit(0)),
                ctor('Right', 'Data.Either', [
                  ctor('Done', 'Control.Monad.Rec.Class', [prop(loc(1), 'acc')]),
                ]),
              ),
            ],
            ctor('Right', 'Data.Either', [
              ctor('Loop', 'Control.Monad.Rec.Class', [
                rec([
                  ['i', subInt(prop(loc(1), 'i'), lit(1))],
                  ['acc', add(prop(loc(1), 'acc'), prop(loc(1), 'i'))],
                ]),
              ]),
            ]),
          ),
        ),
        rec([
          ['i', loc(0)],
          ['acc', lit(0)],
        ]),
      ]),
    ),
  );

  // monadRecMaybe.tailRecM with early Nothing exit and Just(Done)
  const maybeRec = new Tuple(
    'maybeRec',
    abs(
      [0],
      app(prop(v('monadRecMaybe', 'Control.Monad.Rec.Class'), 'tailRecM'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(lt(loc(1), lit(0)), ctor('Nothing', 'Data.Maybe', [])),
              new S.Pair(
                eqInt(loc(1), lit(0)),
                ctor('Just', 'Data.Maybe', [ctor('Done', 'Control.Monad.Rec.Class', [lit(42)])]),
              ),
            ],
            ctor('Just', 'Data.Maybe', [
              ctor('Loop', 'Control.Monad.Rec.Class', [subInt(loc(1), lit(1))]),
            ]),
          ),
        ),
        loc(0),
      ]),
    ),
  );

  // Escaping record state (returned directly in Done s) must NOT be scalarized away
  const escapingRec = new Tuple(
    'escapingRec',
    abs(
      [0],
      app(v('tailRec', 'Control.Monad.Rec.Class'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(
                eqInt(prop(loc(1), 'k'), lit(0)),
                ctor('Done', 'Control.Monad.Rec.Class', [loc(1)]),
              ),
            ],
            ctor('Loop', 'Control.Monad.Rec.Class', [
              rec([
                ['k', subInt(prop(loc(1), 'k'), lit(1))],
                ['v', add(prop(loc(1), 'v'), lit(2))],
              ]),
            ]),
          ),
        ),
        rec([
          ['k', loc(0)],
          ['v', lit(1)],
        ]),
      ]),
    ),
  );

  const php = render([{ recursive: false, bindings: [fibRec, eitherRec, maybeRec, escapingRec] }]);
  const fibSec = php.slice(php.indexOf('// Demo_fibRec'), php.indexOf('// Demo_eitherRec'));
  assert.doesNotMatch(fibSec, /\(object\)\[/, 'scalarized tailRec allocates zero record objects');
  assert.match(fibSec, /goto tco_pure_loop_/, 'tailRec lowers to flat goto loop');
  assert.doesNotMatch(
    php,
    /Control_Monad_Rec_Class_monadRecEither/,
    'monadRecEither lowered directly',
  );
  assert.doesNotMatch(
    php,
    /Control_Monad_Rec_Class_monadRecMaybe/,
    'monadRecMaybe lowered directly',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_fibmajRec(0) !== 0 || \\Demo\\majDemo_fibmajRec(10) !== 55) throw new \\Exception('fibRec');
$eOk = \\Demo\\majDemo_eithermajRec(5);
$eBad = \\Demo\\majDemo_eithermajRec(-1);
if (!($eOk instanceof \\Data\\Either\\Data_Either_Right) || $eOk->value0 !== 15) throw new \\Exception('eitherRec ok');
if (!($eBad instanceof \\Data\\Either\\Data_Either_Left) || $eBad->value0 !== 'neg') throw new \\Exception('eitherRec err');
$mOk = \\Demo\\majDemo_maybemajRec(4);
$mBad = \\Demo\\majDemo_maybemajRec(-2);
if (!($mOk instanceof \\Data\\Maybe\\Data_Maybe_Just) || $mOk->value0 !== 42) throw new \\Exception('maybeRec ok');
if (!($mBad instanceof \\Data\\Maybe\\Data_Maybe_Nothing)) throw new \\Exception('maybeRec err');
$esc = \\Demo\\majDemo_escapingmajRec(3);
if (!is_object($esc) || $esc->k !== 0 || $esc->v !== 7) throw new \\Exception('escapingRec');
`,
  );
});

test('ArrayLoops: array fusion, composeImpl, enumFromTo, List loops, sortWith, nub, foldM & sparse parity', () => {
  const fusedMapMap = new Tuple(
    'fusedMapMap',
    abs(
      [0],
      app(v('arrayMap', 'Data.Functor'), [
        abs([1], mulInt(loc(1), lit(3))),
        app(v('arrayMap', 'Data.Functor'), [abs([2], add(loc(2), lit(1))), loc(0)]),
      ]),
    ),
  );
  // Point-free foldlArray <<< mapWithIndexArray Tuple (scalarized Tuple)
  const indexedSum = new Tuple(
    'indexedSum',
    app(v('composeImpl', 'Control.Semigroupoid'), [
      app(v('foldlArray', 'Data.Foldable'), [
        abs(
          [0, 1],
          add(
            loc(0),
            mulInt(
              add(
                new S.Accessor(
                  loc(1),
                  new S.GetCtorField(
                    q('Tuple', 'Data.Tuple'),
                    'Tuple',
                    T.ProductType.value,
                    'Tuple',
                    'value0',
                    0,
                  ),
                ),
                lit(1),
              ),
              new S.Accessor(
                loc(1),
                new S.GetCtorField(
                  q('Tuple', 'Data.Tuple'),
                  'Tuple',
                  T.ProductType.value,
                  'Tuple',
                  'value1',
                  1,
                ),
              ),
            ),
          ),
        ),
        lit(0),
      ]),
      app(v('mapWithIndexArray', 'Data.FunctorWithIndex'), [v('Tuple', 'Data.Tuple')]),
    ]),
  );
  const filterEven = new Tuple(
    'filterEven',
    abs([0], app(v('filterImpl', 'Data.Array'), [abs([1], gtInt(loc(1), lit(2))), loc(0)])),
  );
  const mapMaybePos = new Tuple(
    'mapMaybePos',
    abs(
      [0],
      app(v('mapMaybe', 'Data.Array'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(
                gtInt(loc(1), lit(0)),
                ctor('Just', 'Data.Maybe', [mulInt(loc(1), lit(10))]),
              ),
            ],
            ctor('Nothing', 'Data.Maybe', []),
          ),
        ),
        loc(0),
      ]),
    ),
  );
  const enumArr = new Tuple(
    'enumArr',
    abs(
      [0, 1],
      app(v('enumFromTo', 'Data.Enum'), [
        v('enumInt', 'Data.Enum'),
        v('unfoldable1Array', 'Data.Unfoldable1'),
        loc(0),
        loc(1),
      ]),
    ),
  );
  const listPipe = new Tuple(
    'listPipe',
    abs(
      [0, 1],
      app(prop(v('foldableList', 'Data.List.Types'), 'foldl'), [
        abs([2, 3], add(loc(2), loc(3))),
        lit(0),
        app(v('listMap', 'Data.List.Types'), [
          abs([4], mulInt(loc(4), lit(2))),
          app(v('filter', 'Data.List'), [
            abs([5], gtInt(loc(5), lit(2))),
            app(v('enumFromTo', 'Data.Enum'), [
              v('enumInt', 'Data.Enum'),
              v('unfoldable1List', 'Data.List.Types'),
              loc(0),
              loc(1),
            ]),
          ]),
        ]),
      ]),
    ),
  );
  const sortRec = new Tuple(
    'sortRec',
    abs(
      [0],
      app(v('sortWith', 'Data.Array'), [
        v('ordInt', 'Data.Ord'),
        abs([1], prop(loc(1), 'k')),
        loc(0),
      ]),
    ),
  );
  const nubStr = new Tuple(
    'nubStr',
    abs([0], app(v('nub', 'Data.Array'), [v('ordString', 'Data.Ord'), loc(0)])),
  );
  const foldMEither = new Tuple(
    'foldMEither',
    abs(
      [0],
      app(v('foldM', 'Data.Foldable'), [
        v('foldableArray', 'Data.Foldable'),
        v('monadEither', 'Data.Either'),
        abs(
          [1, 2],
          new S.Branch(
            [new S.Pair(lt(loc(2), lit(0)), ctor('Left', 'Data.Either', [loc(2)]))],
            ctor('Right', 'Data.Either', [add(loc(1), loc(2))]),
          ),
        ),
        lit(0),
        loc(0),
      ]),
    ),
  );
  const foldMEffect = new Tuple(
    'foldMEffect',
    abs(
      [0],
      new S.EffectDefer(
        app(v('foldM', 'Data.Foldable'), [
          v('foldableArray', 'Data.Foldable'),
          v('monadEffect', 'Effect'),
          abs([1, 2], new S.EffectDefer(new S.EffectPure(add(loc(1), loc(2))))),
          lit(0),
          loc(0),
        ]),
      ),
    ),
  );

  const php = render([
    {
      recursive: false,
      bindings: [
        fusedMapMap,
        indexedSum,
        filterEven,
        mapMaybePos,
        enumArr,
        listPipe,
        sortRec,
        nubStr,
        foldMEither,
        foldMEffect,
      ],
    },
  ]);
  const idxSec = php.slice(php.indexOf('// Demo_indexedSum'), php.indexOf('// Demo_filterEven'));
  assert.doesNotMatch(
    idxSec,
    /new \\Data\\Tuple\\Data_Tuple_Tuple/,
    'Tuple scalarized in fused indexed fold',
  );
  assert.match(php, /\\array_multisort/, 'sortWith ordInt lowers to stable array_multisort');
  assert.match(php, /\\range\(/, 'enumFromTo Int->Array lowers to range');

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_fusedmajMapmajMap([1, 2, 3]) !== [6, 9, 12]) throw new \\Exception('fusedMapMap');
$sparse = [9 => 1, 'k' => 2, 0 => 3];
if (\\Demo\\majDemo_fusedmajMapmajMap($sparse) !== [6, 9, 12]) throw new \\Exception('fusedMapMap sparse');
if (\\Demo\\majDemo_filtermajEven($sparse) !== [3]) throw new \\Exception('filterEven sparse');
if (\\Demo\\majDemo_filtermajEven(new \\ArrayIterator([1, 4, 2, 5])) !== [4, 5]) throw new \\Exception('filterEven iter');
$idxFn = $GLOBALS['Demo_indexedSum'];
if ($idxFn([10, 20, 30]) !== 140) throw new \\Exception('indexedSum');
if (\\Demo\\majDemo_mapmajMaybemajPos([-1, 0, 2, 5]) !== [20, 50]) throw new \\Exception('mapMaybePos');
if (\\Demo\\majDemo_enummajArr(1, 4) !== [1, 2, 3, 4]) throw new \\Exception('enumArr asc');
if (\\Demo\\majDemo_enummajArr(4, 4) !== [4]) throw new \\Exception('enumArr eq');
if (\\Demo\\majDemo_enummajArr(4, 2) !== [4, 3, 2]) throw new \\Exception('enumArr desc');
if (\\Demo\\majDemo_listmajPipe(1, 5) !== 24) throw new \\Exception('listPipe asc');
if (\\Demo\\majDemo_listmajPipe(5, 1) !== 24) throw new \\Exception('listPipe desc');
$recs = [(object)['k'=>2,'id'=>'a'], (object)['k'=>1,'id'=>'b'], (object)['k'=>2,'id'=>'c']];
$sorted = \\Demo\\majDemo_sortmajRec($recs);
if ([$sorted[0]->id, $sorted[1]->id, $sorted[2]->id] !== ['b', 'a', 'c']) throw new \\Exception('sortWith stability');
if (\\Demo\\majDemo_nubmajStr(['01', '1', '01', 'a', '1', 'b']) !== ['01', '1', 'a', 'b']) throw new \\Exception('nub numeric string keys');
$fm1 = \\Demo\\majDemo_foldmajMmajEither([1, 2, 3]);
$fm2 = \\Demo\\majDemo_foldmajMmajEither([1, -7, 3]);
if (!($fm1 instanceof \\Data\\Either\\Data_Either_Right) || $fm1->value0 !== 6) throw new \\Exception('foldM Right');
if (!($fm2 instanceof \\Data\\Either\\Data_Either_Left) || $fm2->value0 !== -7) throw new \\Exception('foldM Left');
if ((\\Demo\\majDemo_foldmajMmajEffect([10, 20, 30]))() !== 60) throw new \\Exception('foldM Effect');
`,
  );
});

test('Wave 6 intrinsics & Printer: Number/Enum/Lazy/Simplify empty string & arity-4 fast currying', () => {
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
  const isEmptyStr = new Tuple(
    'isEmptyStr',
    abs([0], eqInt(app(v('length', 'Data.String.CodeUnits'), [loc(0)]), lit(0))),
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

  const php = render([
    {
      recursive: false,
      bindings: [numChain, charRound, lazyVal, isEmptyStr, quad, stPeekPoke],
    },
  ]);
  assert.match(
    php,
    /\\floor\(\\sqrt\(\\abs\(\\floatval\(/,
    'Data.Number & Int.toNumber lowered to C builtins',
  );
  assert.match(php, /new \\Data\\Lazy\\Phpurs_Lazy/, 'Data.Lazy.defer lowered directly');
  assert.match(php, /->force\(\)/, 'Data.Lazy.force lowered directly');
  assert.match(php, /=== ""/, 'CodeUnits.length s == 0 simplified to s === ""');
  assert.match(php, /if \(\$__num === 2\)/, 'arity-4 wrapper has fast 2-of-4 partial path');
  assert.match(php, /if \(\$__num === 3\)/, 'arity-4 wrapper has fast 3-of-4 partial path');

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_nummajChain(-16) !== 4.0) throw new \\Exception('numChain');
if (\\Demo\\majDemo_charmajRound(65) !== 65 || \\Demo\\majDemo_charmajRound(0x03BB) !== 0x03BB) throw new \\Exception('charRound');
if (\\Demo\\majDemo_lazymajVal(10) !== 30) throw new \\Exception('lazyVal');
if (\\Demo\\majDemo_ismajEmptymajStr('') !== true || \\Demo\\majDemo_ismajEmptymajStr('x') !== false) throw new \\Exception('isEmptyStr');
$q = $GLOBALS['Demo_quad'];
if ($q(1, 2, 3, 4) !== 10 || ($q(1, 2))(3, 4) !== 10 || (($q(1, 2))(3))(4) !== 10 || ($q(1, 2, 3))(4) !== 10) {
  throw new \\Exception('arity-4 fast currying');
}
$box = (object)['value' => [10, 20]];
$p = (\\Demo\\majDemo_stmajPeekmajPoke($box))();
if (!($p instanceof \\Data\\Maybe\\Data_Maybe_Just) || $p->value0 !== 99 || $box->value !== [10, 99, 7]) {
  throw new \\Exception('stPeekPoke');
}
`,
  );
});
