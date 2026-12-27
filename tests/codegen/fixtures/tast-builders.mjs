// Shared TAST/CoreFn AST builders, module rendering, and PHP execution helpers
// for direct codegen and optimization-pass tests.
import assert from 'node:assert/strict';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Just, Nothing } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { empty as emptyMap, fromFoldable } from '../../../output/Data.Map/index.js';
import { empty as emptySet } from '../../../output/Data.Set/index.js';
import { foldableArray } from '../../../output/Data.Foldable/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { execPhpCode, withRuntime } from './runtime.mjs';

export {
  S,
  T,
  Just,
  Nothing,
  Tuple,
  emptyMap,
  emptySet,
  fromFoldable,
  foldableArray,
  translate,
  printPhpFile,
};

// Resolve a PHP source file inside a sibling phpurs-* library checkout.
const siblingRoot =
  process.env.PHPURS_SIBLING_ROOT || fileURLToPath(new URL('../../../..', import.meta.url));
export const siblingPhp = (rel) => path.join(siblingRoot, rel).replaceAll('\\', '/');

// Common CoreFn type constants.
export const int = T.Int.value;
export const num = T.Number.value;
export const bool = T.Boolean.value;
export const str = T.String.value;
export const unit = T.Unit.value;
export const any = T.Any.value;

// CoreFn / PBO syntax builders.
export const q = (name, mod = 'Demo') => new T.Qualified(new Just(mod), name);
export const v = (name, mod = 'Demo') => new S.Var(q(name, mod));
export const loc = (lvl, name = 'x' + lvl) => new S.Local(new Just(name), lvl);
export const typed = (ty, expr) => new S.Typed(ty, expr);
export const lit = (n) => new S.Lit(new T.LitInt(n));
export const litStr = (s) => new S.Lit(new T.LitString(s));
export const litNum = (n) => new S.Lit(new T.LitNumber(n));
export const litBool = (b) => new S.Lit(new T.LitBoolean(b));
export const litArr = (xs) => new S.Lit(new T.LitArray(xs));
export const app = (fn, args) => new S.App(fn, args);
export const uapp = (fn, args) => new S.UncurriedApp(fn, args);
export const abs = (ns, body) =>
  new S.Abs(
    ns.map((n) => new Tuple(new Just('x' + n), n)),
    body,
  );
export const absNamed = (name, lvl, body) => new S.Abs([new Tuple(new Just(name), lvl)], body);
export const let_ = (lvl, val, body, name = 'x' + lvl) => new S.Let(new Just(name), lvl, val, body);
export const letRec = (lvl, bindings, body) =>
  new S.LetRec(
    lvl,
    bindings.map((b) => (b instanceof Tuple ? b : new Tuple(b[0], b[1]))),
    body,
  );
export const branch = (pairs, def) =>
  new S.Branch(
    pairs.map((p) => (p instanceof S.Pair ? p : new S.Pair(p[0], p[1]))),
    def,
  );
export const fail = (msg = 'Failed pattern match') => new S.Fail(msg);
export const ebind = (name, lvl, val, body) =>
  new S.EffectBind(name == null ? Nothing.value : new Just(name), lvl, val, body);
export const epure = (e) => new S.EffectPure(e);
export const defer = (e) => new S.EffectDefer(e);
export const nonRec = (name, expr) => ({ recursive: false, bindings: [new Tuple(name, expr)] });
export const recGroup = (name, expr) => ({ recursive: true, bindings: [new Tuple(name, expr)] });
export const rec = (entries) =>
  new S.Lit(new T.LitRecord(entries.map(([k, val]) => new T.Prop(k, val))));
export const prop = (e, k) => new S.Accessor(e, new S.GetProp(k));
export const ctor = (tag, mod, args, typeName = 'Step') =>
  new S.CtorSaturated(
    q(tag, mod),
    T.SumType.value,
    typeName,
    tag,
    args.map((e, i) => new Tuple('value' + i, e)),
  );
export const productCtor = (tag, mod, args, typeName = tag) =>
  new S.CtorSaturated(
    q(tag, mod),
    T.ProductType.value,
    typeName,
    tag,
    args.map((e, i) => new Tuple('value' + i, e)),
  );
export const ctorField = (e, ctorName, mod, ctorType, typeName, i) =>
  new S.Accessor(
    e,
    new S.GetCtorField(q(ctorName, mod), ctorType, typeName, ctorName, 'value' + i, i),
  );
export const productField = (e, ctorName, i, mod = 'Demo', typeName = ctorName) =>
  ctorField(e, ctorName, mod, T.ProductType.value, typeName, i);
export const sumField = (e, ctorName, typeName, i, mod = 'Demo') =>
  ctorField(e, ctorName, mod, T.SumType.value, typeName, i);
export const justVal0 = (e) => sumField(e, 'Just', 'Maybe', 0, 'Data.Maybe');

// Common standard-library constructor and Ord helpers.
export const justCtor = (x) => ctor('Just', 'Data.Maybe', [x], 'Maybe');
export const nothingCtor = () => ctor('Nothing', 'Data.Maybe', [], 'Maybe');
export const leftCtor = (x) => ctor('Left', 'Data.Either', [x], 'Either');
export const rightCtor = (x) => ctor('Right', 'Data.Either', [x], 'Either');
export const tupleCtor = (a, b) => productCtor('Tuple', 'Data.Tuple', [a, b], 'Tuple');
export const tupleField = (e, idx) => productField(e, 'Tuple', idx, 'Data.Tuple');
export const ordCtor = (name) => ctor(name, 'Data.Ordering', [], 'Ordering');
export const ordImpl = (name, a, b) =>
  app(v(name, 'Data.Ord'), [ordCtor('LT'), ordCtor('EQ'), ordCtor('GT'), a, b]);
export const ordImplU = (name, a, b) =>
  uapp(v(name, 'Data.Ord'), [ordCtor('LT'), ordCtor('EQ'), ordCtor('GT'), a, b]);

// Primitive operator builders.
export const add = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpAdd.value), a, b));
export const subInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpSubtract.value), a, b));
export const mulInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpMultiply.value), a, b));
export const modInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntNum(S.OpMod.value), a, b));
export const addNum = (a, b) => new S.PrimOp(new S.Op2(new S.OpNumberNum(S.OpAdd.value), a, b));
export const bandInt = (a, b) => new S.PrimOp(new S.Op2(S.OpIntBitAnd.value, a, b));
export const lt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpLt.value), a, b));
export const lte = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpLte.value), a, b));
export const gtInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpGt.value), a, b));
export const gte = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpGte.value), a, b));
export const eqInt = (a, b) => new S.PrimOp(new S.Op2(new S.OpIntOrd(S.OpEq.value), a, b));
export const eqChar = (a, b) => new S.PrimOp(new S.Op2(new S.OpCharOrd(S.OpEq.value), a, b));
export const strAppend = (a, b) => new S.PrimOp(new S.Op2(S.OpStringAppend.value, a, b));
export const boolAnd = (a, b) => new S.PrimOp(new S.Op2(S.OpBooleanAnd.value, a, b));
export const boolNot = (e) => new S.PrimOp(new S.Op1(S.OpBooleanNot.value, e));
export const isTag = (tag, mod, e) => new S.PrimOp(new S.Op1(new S.OpIsTag(q(tag, mod)), e));

// Minimal PBO module wrapper and PHP code renderer.
export function makeModule(bindings, extra = {}) {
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
    ...extra,
  };
}

export function renderModule(mod) {
  const file = translate([])(mod);
  return printPhpFile(false)('')(file.arities)(file);
}

export function render(bindings, extra = {}) {
  return renderModule(makeModule(bindings, extra));
}

// Standard library ADT and Enum runtime stubs for executing isolated Demo modules.
export const stdAdtStubs = `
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

export const orderingStub = `
namespace Data\\Ordering {
  if (!class_exists(__NAMESPACE__ . '\\\\Data_Ordering_LT')) {
    final class Data_Ordering_LT { public const TAG = 'LT'; public static $instance; }
    final class Data_Ordering_EQ { public const TAG = 'EQ'; public static $instance; }
    final class Data_Ordering_GT { public const TAG = 'GT'; public static $instance; }
    Data_Ordering_LT::$instance = new Data_Ordering_LT();
    Data_Ordering_EQ::$instance = new Data_Ordering_EQ();
    Data_Ordering_GT::$instance = new Data_Ordering_GT();
  }
}
`;

export const codeUnitsStub = `
namespace Data\\String\\CodeUnits {
  eval('namespace Data\\\\String\\\\CodeUnits; ' . preg_replace('/^<\\?php/', '', file_get_contents('${siblingPhp('phpurs-strings/src/Data/String/CodeUnits.php')}')));
  function majData_majString_majCodemajUnits_uncons__phpurs_exact($s) {
    $ch = phpurs_cu_char_at($s, 0);
    if ($ch === null) return \\Data\\Maybe\\Data_Maybe_Nothing::$instance;
    return new \\Data\\Maybe\\Data_Maybe_Just((object)['head' => $ch, 'tail' => substr($s, strlen($ch))]);
  }
}
`;

export function runPhp(php, checks) {
  const out = execPhpCode(withRuntime(php + '\n' + checks + '\necho "OK\\n";'), { raw: true });
  assert.equal(out, 'OK\n');
}

export function runPhpWithStubs(php, checks, extraStubs = '') {
  const body = php.replace(/^<\?php\s*/, '');
  const wrapped =
    '<?php\n' +
    stdAdtStubs +
    '\n}\n' +
    extraStubs +
    '\n' +
    body.replace(/^namespace Demo;/m, 'namespace Demo {') +
    '\n}\nnamespace {\n' +
    checks +
    '\necho "OK\\n";\n}';
  const out = execPhpCode(withRuntime(wrapped), { raw: true });
  assert.equal(out, 'OK\n');
}
