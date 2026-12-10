// Shared CoreFn module builders and renderers for golden PHP cases.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { empty as emptySet } from '../../../output/Data.Set/index.js';
import { translate } from '../../../output/Phpurs.CodeGen/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { bundleHeader } from '../../../output/Phpurs.Printer.Runtime/index.js';

export const int = T.Int.value;

export const q = (identifier, moduleName = 'Demo') =>
  new T.Qualified(new Just(moduleName), identifier);

export const typed = (type, expression) => new S.Typed(type, expression);

export const local = (level, type = int) => typed(type, new S.Local(new Just('x' + level), level));

export const litInt = (value) => new S.Lit(new T.LitInt(value));

export const typedLitInt = (value) => typed(int, litInt(value));

export const call = (identifier, args, moduleName = 'Demo') =>
  new S.App(new S.Var(q(identifier, moduleName)), args);

export const branch = (condition, yes, no) => new S.Branch([new S.Pair(condition, yes)], no);

export const intOrd = (op, left, right) => new S.PrimOp(new S.Op2(new S.OpIntOrd(op), left, right));

export const intNum = (op, left, right) => new S.PrimOp(new S.Op2(new S.OpIntNum(op), left, right));

export function fn(identifier, args, ret, body) {
  return new Tuple(
    identifier,
    typed(
      new T.Func(args, ret),
      new S.Abs(
        args.map((_, level) => new Tuple(new Just('x' + level), level)),
        typed(ret, body),
      ),
    ),
  );
}

export function nonRecGroups(bindings) {
  return bindings.map((binding) => ({ recursive: false, bindings: [binding] }));
}

export function demoModule({ name = 'Demo', bindings, dataDecls = [] }) {
  return {
    name,
    bindings,
    dataDecls,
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

export function renderModular(module, fileName = `${module.name}.php`) {
  const file = translate([])(module);
  return { [fileName]: printPhpFile(false)('')(file.arities)(file) };
}

export function renderBundle(module, fileName = 'bundle.php') {
  const file = translate([])(module);
  return { [fileName]: bundleHeader + printPhpFile(true)('')(file.arities)(file) };
}
