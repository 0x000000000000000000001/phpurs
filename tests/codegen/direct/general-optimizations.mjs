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

test('Wave 7-9: UncurriedFn, safe int32 mul parity, LetRecLift, Simplify ctor-let/const/force-defer', () => {
  const mul = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpMultiply.value), a, b));
  const sub = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpSubtract.value), a, b));
  const lte = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpLte.value), a, b));

  // UncurriedAbs 5-arg function
  const fn5 = new Tuple(
    'fn5',
    new S.UncurriedAbs(
      [0, 1, 2, 3, 4].map((n) => new Tuple(new Just('a' + n), n)),
      add(add(loc(0, 'a0'), loc(1, 'a1')), add(loc(2, 'a2'), add(loc(3, 'a3'), loc(4, 'a4')))),
    ),
  );
  // Int32 multiply: small constant fast-path vs large overflow exact JS Math.imul parity
  const mulSmall = new Tuple('mulSmall', abs([0], mul(loc(0), lit(13))));
  const mulBig = new Tuple('mulBig', abs([0, 1], mul(loc(0), loc(1))));
  // Simplify: force (defer (\_ -> x + 7)) -> x + 7; 1-arg const + 2-arg compose; tryElimCtorLet
  const forceDefer = new Tuple(
    'forceDefer',
    abs(
      [0],
      app(v('force', 'Data.Lazy'), [app(v('defer', 'Data.Lazy'), [abs([1], add(loc(0), lit(7)))])]),
    ),
  );
  const ctorElim = new Tuple(
    'ctorElim',
    abs(
      [0],
      new S.Let(
        new Just('t'),
        1,
        ctor('Tuple', 'Data.Tuple', [add(loc(0), lit(1)), add(loc(0), lit(2))]),
        add(
          new S.Accessor(
            loc(1, 't'),
            new S.GetCtorField(q('Tuple', 'Data.Tuple'), 'Tuple', 'Tuple', 'Tuple', 'value0', 0),
          ),
          new S.Accessor(
            loc(1, 't'),
            new S.GetCtorField(q('Tuple', 'Data.Tuple'), 'Tuple', 'Tuple', 'Tuple', 'value1', 1),
          ),
        ),
      ),
    ),
  );
  // LetRecLift: top-level unwrap + mutual local lifting with curried nested apps
  const mutualEvenOdd = new Tuple(
    'mutualEvenOdd',
    abs(
      [0],
      new S.LetRec(
        1,
        [
          new Tuple(
            'isEv',
            abs(
              [2],
              new S.Branch(
                [new S.Pair(lte(loc(2), lit(0)), lit(1))],
                app(loc(1, 'isOd'), [sub(loc(2), lit(1))]),
              ),
            ),
          ),
          new Tuple(
            'isOd',
            abs(
              [3],
              new S.Branch(
                [new S.Pair(lte(loc(3), lit(0)), lit(0))],
                app(loc(1, 'isEv'), [sub(loc(3), lit(1))]),
              ),
            ),
          ),
        ],
        app(loc(1, 'isEv'), [loc(0)]),
      ),
    ),
  );

  const php = render([
    { recursive: false, bindings: [fn5, mulSmall, mulBig, forceDefer, ctorElim, mutualEvenOdd] },
  ]);

  assert.doesNotMatch(php, /Phpurs_Lazy/, 'force (defer ...) eliminated completely');
  assert.doesNotMatch(php, /Data_Tuple_Tuple/, 'non-escaping CtorSaturated Let scalar-replaced');
  assert.match(php, /__phpurs_lift_/, 'mutual local LetRec lifted to private module workers');
  assert.match(
    php,
    /\$GLOBALS\['Demo_mulSmall'\] = majDemo_mulmajSmall__phpurs_exact\(\.\.\.\);/,
    '1-arg non-callable global binds directly to exact function',
  );

  runPhp(
    php,
    `
if (\\Demo\\majDemo_fn5(1, 2, 3, 4, 5) !== 15) throw new \\Exception('fn5');
if (\\Demo\\majDemo_mulmajSmall(100) !== 1300) throw new \\Exception('mulSmall');
// Exact JS Int Semiring (float64 multiply then | 0) parity when product exceeds 2^53:
// In JS: (1000000007 * 1000000009) | 0 === 1628479488 (differs from 64-bit integer low32 -2046103693)
$p = \\Demo\\majDemo_mulmajBig(1000000007, 1000000009);
if ($p !== 1628479488) throw new \\Exception('mulBig parity: ' . $p);
if (\\Demo\\majDemo_forcemajDefer(5) !== 12) throw new \\Exception('forceDefer');
if (\\Demo\\majDemo_ctormajElim(10) !== 23) throw new \\Exception('ctorElim');
if (\\Demo\\majDemo_mutualmajEvenmajOdd(10) !== 1 || \\Demo\\majDemo_mutualmajEvenmajOdd(11) !== 0) {
  throw new \\Exception('mutualEvenOdd');
}
`,
  );
});

test('Wave 9A+9C: TcoRecordOpt swap staging & OrdSpec numeric-string + custom Ord fallback', () => {
  const sub = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpSubtract.value), a, b));
  const lte = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpLte.value), a, b));

  // TCO loop swapping record fields via record update (tests unique-ownership single-clone + RHS staging)
  const swapLoop = new Tuple(
    'swapLoop',
    abs(
      [0, 1],
      new S.Branch(
        [new S.Pair(lte(loc(0), lit(0)), add(prop(loc(1), 'a'), prop(loc(1), 'b')))],
        app(v('swapLoop'), [
          sub(loc(0), lit(1)),
          new S.Update(loc(1), [
            new T.Prop('a', prop(loc(1), 'b')),
            new T.Prop('b', add(prop(loc(1), 'a'), lit(1))),
          ]),
        ]),
      ),
    ),
  );

  // Polymorphic comparator function eligible for OrdSpec Phase A (LT / EQ / GT)
  const cmp3 = new Tuple(
    'cmp3',
    abs(
      [0, 1, 2],
      new S.Let(
        new Just('o'),
        3,
        app(loc(0), [loc(1), loc(2)]),
        new S.Branch(
          [
            new S.Pair(isTag('LT', 'Data.Ordering', loc(3, 'o')), lit(-1)),
            new S.Pair(isTag('EQ', 'Data.Ordering', loc(3, 'o')), lit(0)),
          ],
          lit(1),
        ),
      ),
    ),
  );

  const php = render([
    { recursive: true, bindings: [swapLoop] },
    { recursive: false, bindings: [cmp3] },
  ]);

  assert.match(php, /__phpurs_ord_native/, 'OrdSpec specialized comparator worker');

  runPhpWithStubs(
    php,
    `
eval('namespace Data\\Ordering;
  final class Data_Ordering_LT { public static $instance; } Data_Ordering_LT::$instance = new Data_Ordering_LT();
  final class Data_Ordering_EQ { public static $instance; } Data_Ordering_EQ::$instance = new Data_Ordering_EQ();
  final class Data_Ordering_GT { public static $instance; } Data_Ordering_GT::$instance = new Data_Ordering_GT();
');
$orig = (object)['a' => 10, 'b' => 20];
$res = \\Demo\\majDemo_swapmajLoop(5, $orig);
// Step0:(10,20) -> 1:(20,11) -> 2:(11,21) -> 3:(21,12) -> 4:(12,22) -> 5:(22,13) => 35
if ($res !== 35) throw new \\Exception('swapLoop result: ' . $res);
if ($orig->a !== 10 || $orig->b !== 20) throw new \\Exception('swapLoop mutated caller object');

$primCmp = static function($x, $y) {
  return $x < $y ? \\Data\\Ordering\\Data_Ordering_LT::$instance
    : ($x === $y ? \\Data\\Ordering\\Data_Ordering_EQ::$instance
    : \\Data\\Ordering\\Data_Ordering_GT::$instance);
};
$GLOBALS['__phpurs_ord_int_cmp'] = $primCmp;
$GLOBALS['__phpurs_ord_str_cmp'] = $primCmp;
$revCmp = static function($x, $y) {
  return $x > $y ? \\Data\\Ordering\\Data_Ordering_LT::$instance
    : ($x === $y ? \\Data\\Ordering\\Data_Ordering_EQ::$instance
    : \\Data\\Ordering\\Data_Ordering_GT::$instance);
};
if (\\Demo\\majDemo_cmp3($primCmp, 1, 2) !== -1) throw new \\Exception('ordSpec int LT');
if (\\Demo\\majDemo_cmp3($primCmp, 2, 2) !== 0) throw new \\Exception('ordSpec int EQ');
if (\\Demo\\majDemo_cmp3($primCmp, 3, 2) !== 1) throw new \\Exception('ordSpec int GT');
// Critical PHP numeric-string edge case: "01" < "1" is false AND "01" === "1" is false -> GT!
if (\\Demo\\majDemo_cmp3($primCmp, '01', '1') !== 1) throw new \\Exception('ordSpec numeric string 01 vs 1');
if (\\Demo\\majDemo_cmp3($primCmp, '1', '01') !== 1) throw new \\Exception('ordSpec numeric string 1 vs 01');
if (\\Demo\\majDemo_cmp3($primCmp, 'a', 'b') !== -1) throw new \\Exception('ordSpec string LT');
// Custom non-primitive comparator must fall back cleanly
if (\\Demo\\majDemo_cmp3($revCmp, 1, 2) !== 1 || \\Demo\\majDemo_cmp3($revCmp, 2, 1) !== -1) {
  throw new \\Exception('ordSpec custom fallback');
}
`,
  );
});

test('Wave 9D: Branch-of-Abs eta-lifting, Effect-TCO repeatability, and closure global CAF slots', () => {
  const gte = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpGte.value), a, b));

  // loop i n = if i >= n then const (\s -> EffectPure s) else \r s -> EffectBind (EffectPure (s + r)) (\s2 -> loop (i + 1) n r s2)
  const effLoop = new Tuple(
    'effLoop',
    abs(
      [0, 1],
      new S.Branch(
        [
          new S.Pair(
            gte(loc(0), loc(1)),
            app(v('const', 'Data.Function'), [
              abs([2], new S.EffectDefer(new S.EffectPure(loc(2)))),
            ]),
          ),
        ],
        abs(
          [3, 4],
          new S.EffectDefer(
            new S.EffectBind(
              new Just('s2'),
              5,
              new S.EffectPure(add(loc(4), loc(3))),
              app(app(v('effLoop'), [add(loc(0), lit(1)), loc(1)]), [loc(3), loc(5, 's2')]),
            ),
          ),
        ),
      ),
    ),
  );

  // Capturing closure containing a closed inner closure -> must hoist to $GLOBALS CAF slot (initialized once)
  const makeAdder = new Tuple(
    'makeAdder',
    abs([0], abs([1], add(loc(0), app(abs([2], add(loc(2), lit(1))), [loc(1)])))),
  );

  const php = render([
    { recursive: true, bindings: [effLoop] },
    { recursive: false, bindings: [makeAdder] },
  ]);

  assert.match(
    php,
    /tco_loop_Demo_effLoop:/,
    'Branch-of-Abs + Effect-TCO lowered to flat goto loop',
  );
  assert.doesNotMatch(php, /Data_Function_const/, '1-arg const lowered');

  runPhp(
    php,
    `
$thunk = \\Demo\\majDemo_effmajLoop(0, 50000, 3, 10);
$r1 = $thunk();
$r2 = $thunk();
if ($r1 !== 150010 || $r2 !== 150010) {
  throw new \\Exception("effLoop repeatability/TCO failed: r1=$r1 r2=$r2");
}
if (\\Demo\\majDemo_makemajAdder(10, 5) !== 16) throw new \\Exception('makeAdder');
`,
  );
});

test('Wave 9C-9E FFI runtime: CodeUnits cache, Int/Number fromString, Union, Lazy, Traversable StateT', () => {
  const res = spawnSync('php', ['-d', 'xdebug.mode=off', '-d', 'opcache.enable_cli=0'], {
    input: `<?php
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
  $cu = eval('namespace Data\\String\\CodeUnits; ' . preg_replace('/^<\\?php/', '', file_get_contents('/Users/0x1/Documents/htdocs/phpurs/phpurs-strings/src/Data/String/CodeUnits.php')));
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
namespace Data\\Int {
  $intFfi = eval('namespace Data\\Int; ' . preg_replace('/^<\\?php/', '', file_get_contents('/Users/0x1/Documents/htdocs/phpurs/phpurs-integers/src/Data/Int.php')));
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
  $numFfi = eval('namespace Data\\Number; ' . preg_replace('/^<\\?php/', '', file_get_contents('/Users/0x1/Documents/htdocs/phpurs/phpurs-numbers/src/Data/Number.php')));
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
  $u = eval('namespace Record\\Unsafe\\Union; ' . preg_replace('/^<\\?php/', '', file_get_contents('/Users/0x1/Documents/htdocs/phpurs/phpurs-record/src/Record/Unsafe/Union.php')));
  $res = ($u['unsafeUnionFn'])((object)['a' => null, '0' => 'left'], (object)['a' => 1, 'b' => 2, '0' => 'right']);
  if (!property_exists($res, 'a') || $res->a !== null || $res->b !== 2 || $res->{'0'} !== 'left') {
    throw new \\Exception('unsafeUnionFn null/numeric parity');
  }
}
namespace Data\\Lazy {
  eval('namespace Data\\Lazy; ' . preg_replace('/^<\\?php/', '', file_get_contents('/Users/0x1/Documents/htdocs/phpurs/phpurs-lazy/src/Data/Lazy.php')));
  $ofNull = Phpurs_Lazy::of(null);
  if (!$ofNull->done || $ofNull->force() !== null) throw new \\Exception('Lazy::of(null)');
  $runs = 0;
  $lz = new Phpurs_Lazy(static function() use (&$runs) { $runs++; return 99; });
  if ($lz->force() !== 99 || $lz->force() !== 99 || $runs !== 1) throw new \\Exception('Lazy memo');
}
namespace Data\\Traversable {
  $t = eval('namespace Data\\Traversable; ' . preg_replace('/^<\\?php/', '', file_get_contents('/Users/0x1/Documents/htdocs/phpurs/phpurs-foldable-traversable/src/Data/Traversable.php')));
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
  // Custom non-State Applicative (Array) must NOT trigger State fast path
  $arrPure = static fn($a) => [$a];
  $arrMap = static fn($f, $xs) => array_map($f, $xs);
  $arrApply = static function($fs, $xs) { $o = []; foreach ($fs as $f) foreach ($xs as $x) $o[] = $f($x); return $o; };
  $travArr = ($t['traverseArrayImpl'])($arrApply, $arrMap, $arrPure);
  $ar = $travArr(static fn($x) => [$x, -$x], [1, 2]);
  if ($ar !== [[1, 2], [1, -2], [-1, 2], [-1, -2]]) throw new \\Exception('Array traverse fallback failed');
  echo "OK\\n";
}
`,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.equal(res.stdout, 'OK\n');
  assert.equal(res.stderr, '');
});
