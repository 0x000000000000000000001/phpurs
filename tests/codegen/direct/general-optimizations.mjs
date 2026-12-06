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
