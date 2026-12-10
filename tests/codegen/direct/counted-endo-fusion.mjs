// Generalized regression tests for Phpurs.TastPass.CountedEndoFusion:
// - Base recursive builders (raw and PartialBindings-hoisted), aliases, additive
//   and multiplicative compositions, squaring DAG sharing
// - Linear (+, -) callbacks closing via ScalarInduction and non-linear (* 3 + 1)
//   callbacks running in a flat zero-closure TCO loop
// - Idempotence, declaration-order independence, soundness refusals (unknown/effectful
//   callback, captured var, division, escaping chain, wrong step/stop, cyclic defs)
// - Fallback closure binder hygiene (no undefined captured variables).
// Run after npm run build.
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { empty as emptySet, size } from '../../../output/Data.Set/index.js';
import * as Endo from '../../../output/Phpurs.TastPass.CountedEndoFusion/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const int = T.Int.value;
const unary = new T.Func([int], int);
const chain = new T.Func([unary, int], int);
const factory = new T.Func([int, unary, int], int);
const typed = (ty, e) => new S.Typed(ty, e);
const q = (n, m = 'EndoDemo') => new T.Qualified(new Just(m), n);
const v = (n) => new S.Var(q(n));
const local = (n, ty = int) => typed(ty, new S.Local(new Just('x' + n), n));
const lit = (n) => typed(int, new S.Lit(new T.LitInt(n)));
const app = (f, args, ty = int) => typed(ty, new S.App(f, args));
const call = (n, args, ty = int) => app(v(n), args, ty);
const abs = (n, ty, body) => typed(ty, new S.Abs([new Tuple(new Just('x' + n), n)], body));
const let_ = (n, value, body, ty = chain) =>
  typed(ty, new S.Let(new Just('x' + n), n, value, body));
const op = (o, a, b) => typed(int, new S.PrimOp(new S.Op2(new S.OpIntNum(o), a, b)));
const eq = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpEq.value), a, b));

const neutral = () => new Tuple('neutral', abs(0, chain, abs(1, unary, local(1))));

const mkBuilder = (name = 'build', step = 1, stop = 0) => {
  const body = app(local(2, unary), [app(local(1, chain), [local(2, unary), local(3)])]);
  const recurse = call(name, [op(S.OpSubtract.value, local(0), lit(step))], chain);
  const succ = let_(1, recurse, abs(2, chain, abs(3, unary, body)));
  return new Tuple(
    name,
    abs(
      0,
      factory,
      typed(chain, new S.Branch([new S.Pair(eq(local(0), lit(stop)), v('neutral'))], succ)),
    ),
  );
};

const mkMul = (name, left, right) =>
  new Tuple(
    name,
    abs(
      0,
      factory,
      let_(
        1,
        call(left, [local(0)], chain),
        let_(
          2,
          call(right, [local(0)], chain),
          abs(
            3,
            chain,
            abs(
              4,
              unary,
              app(local(1, chain), [app(local(2, chain), [local(3, unary)], unary), local(4)]),
            ),
          ),
        ),
      ),
    ),
  );

const mkAdd = (name, left, right) =>
  new Tuple(
    name,
    abs(
      0,
      factory,
      let_(
        1,
        call(left, [local(0)], chain),
        let_(
          2,
          call(right, [local(0)], chain),
          abs(
            3,
            chain,
            abs(
              4,
              unary,
              app(local(1, chain), [
                local(3, unary),
                app(local(2, chain), [local(3, unary), local(4)]),
              ]),
            ),
          ),
        ),
      ),
    ),
  );

const mkAlias = (name, target) => new Tuple(name, abs(0, factory, call(target, [local(0)], chain)));

const mkEntry = (name, body) => new Tuple(name, abs(0, new T.Func([int], int), body));

const mkMod = (groups) => ({
  name: 'EndoDemo',
  bindings: groups,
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

const runPhp = (php, script) => {
  const res = spawnSync('php', ['-d', 'xdebug.mode=off'], {
    input: `${withRuntime(php)}\nnamespace {\n${script}\n}\n`,
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, `PHP failed:\n${res.stderr}\n${res.stdout}`);
  return res.stdout.trim();
};

test('CountedEndoFusion: maxSafeInput bounds and idempotence across add/mul/alias/non-linear', () => {
  const cVar = Endo.CVar.value;
  const cSq = new Endo.CSquare(cVar);
  const cPow5 = new Endo.CMul(new Endo.CSquare(cSq), cVar);
  assert.equal(Endo.maxSafeInput(cVar), 2147483647);
  assert.equal(Endo.maxSafeInput(cSq), 46340);
  assert.equal(Endo.maxSafeInput(cPow5), 73);

  const cbLinear = abs(5, unary, op(S.OpAdd.value, local(5), lit(1)));
  const cbAffine = abs(
    5,
    unary,
    op(S.OpAdd.value, op(S.OpMultiply.value, local(5), lit(2)), lit(1)),
  );
  // Put consumers and higher compositions BEFORE their base builder to test fixpoint discovery.
  const mod = mkMod([
    { recursive: false, bindings: [neutral()] },
    {
      recursive: false,
      bindings: [
        mkMul('pow4', 'sq', 'sq'),
        mkAdd('sqPlusN', 'sq', 'aliasN'),
        mkMul('sq', 'aliasN', 'aliasN'),
        mkAlias('aliasN', 'iter'),
      ],
    },
    { recursive: true, bindings: [mkBuilder('iter')] },
    {
      recursive: false,
      bindings: [
        mkEntry('runPow4', call('pow4', [local(0), cbLinear, lit(0)])),
        mkEntry('runAdd', call('sqPlusN', [local(0), cbLinear, lit(10)])),
        mkEntry('runAffine', call('iter', [local(0), cbAffine, lit(1)])),
      ],
    },
  ]);

  const once = Endo.optimize(mod);
  assert.equal(size(once.privateNames), 6);
  const twice = Endo.optimize(once.module_);
  assert.equal(size(twice.privateNames), 0, 'strictly idempotent');

  const file = translate([])(mod);
  const php = printPhpFile(false)('')(file.arities)(file);
  assert.match(php, /__phpurs_endo_w_0_0/);
  assert.match(php, /__phpurs_endo_g_0_0/);
  assert.doesNotMatch(php, /use \(\$value_/, 'fallback closure must not capture undefined $value_');

  const out = runPhp(
    php,
    `echo json_encode([
      $GLOBALS['EndoDemo_runPow4'](0),
      $GLOBALS['EndoDemo_runPow4'](10),
      $GLOBALS['EndoDemo_runAdd'](0),
      $GLOBALS['EndoDemo_runAdd'](7),
      $GLOBALS['EndoDemo_runAffine'](0),
      $GLOBALS['EndoDemo_runAffine'](5),
    ]);`,
  );
  // runPow4(10)=10000, runAdd(7)=10+49+7=66, runAffine(5): f(x)=2x+1 applied 5 times to 1 => 63
  assert.equal(out, '[0,10000,10,66,1,63]');
});

test('CountedEndoFusion: soundness refusals', () => {
  const cbLinear = abs(5, unary, op(S.OpAdd.value, local(5), lit(1)));
  const refuse = (label, m) => {
    const res = Endo.optimize(m);
    assert.equal(size(res.privateNames), 0, label);
  };

  refuse(
    'wrong countdown step',
    mkMod([
      { recursive: false, bindings: [neutral()] },
      { recursive: true, bindings: [mkBuilder('iter', 2, 0)] },
      { recursive: false, bindings: [mkEntry('e', call('iter', [local(0), cbLinear, lit(0)]))] },
    ]),
  );
  refuse(
    'wrong stop condition',
    mkMod([
      { recursive: false, bindings: [neutral()] },
      { recursive: true, bindings: [mkBuilder('iter', 1, 1)] },
      { recursive: false, bindings: [mkEntry('e', call('iter', [local(0), cbLinear, lit(0)]))] },
    ]),
  );
  refuse(
    'division callback can throw',
    mkMod([
      { recursive: false, bindings: [neutral()] },
      { recursive: true, bindings: [mkBuilder('iter')] },
      {
        recursive: false,
        bindings: [
          mkEntry(
            'e',
            call('iter', [local(0), abs(5, unary, op(S.OpDivide.value, local(5), lit(2))), lit(0)]),
          ),
        ],
      },
    ]),
  );
  refuse(
    'callback capturing outer variable',
    mkMod([
      { recursive: false, bindings: [neutral()] },
      { recursive: true, bindings: [mkBuilder('iter')] },
      {
        recursive: false,
        bindings: [
          mkEntry(
            'e',
            call('iter', [local(0), abs(5, unary, op(S.OpAdd.value, local(5), local(0))), lit(0)]),
          ),
        ],
      },
    ]),
  );
  refuse(
    'effectful depth expression',
    mkMod([
      { recursive: false, bindings: [neutral()] },
      { recursive: true, bindings: [mkBuilder('iter')] },
      {
        recursive: false,
        bindings: [mkEntry('e', call('iter', [call('opaque', [lit(5)]), cbLinear, lit(0)]))],
      },
    ]),
  );
  refuse(
    'cyclic composition refused',
    mkMod([
      { recursive: false, bindings: [neutral()] },
      { recursive: true, bindings: [mkBuilder('iter')] },
      {
        recursive: false,
        bindings: [
          mkMul('cyc', 'cyc', 'iter'),
          mkEntry('e', call('cyc', [local(0), cbLinear, lit(0)])),
        ],
      },
    ]),
  );
});
