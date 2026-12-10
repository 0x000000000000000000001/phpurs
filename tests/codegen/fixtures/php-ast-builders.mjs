// Shared PHP AST builders, file/printer helpers, and closed-ADT map helpers
// for phppass/ and printer/ test suites.
import * as Ast from '../../../output/Phpurs.PhpAst/index.js';
import { Just, Nothing } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { empty as emptyMap, fromFoldable } from '../../../output/Data.Map/index.js';
import { fromFoldable as setFromFoldable } from '../../../output/Data.Set/index.js';
import { ordString } from '../../../output/Data.Ord/index.js';
import { foldableArray } from '../../../output/Data.Foldable/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';

export { Ast, Just, Nothing, Tuple, emptyMap, printPhpFile };

export const v = (name) => new Ast.PhpVar(name);
export const int = (n) => new Ast.PhpInt(n);
export const num = (n) => new Ast.PhpNumber(n);
export const str = (s) => new Ast.PhpString(s);
export const bool = (b) => new Ast.PhpBoolean(b);
export const nil = Ast.PhpNull.value;
export const bin = (op, l, r) => new Ast.PhpBinOp(op, l, r);
export const un = (op, e) => new Ast.PhpUnaryOp(op, e);
export const assign = (name, expr) => new Ast.PhpAssign(name, expr);
export const assignExpr = (lhs, rhs) => new Ast.PhpAssignExpr(lhs, rhs);
export const ret = (expr) => new Ast.PhpReturn(expr);
export const prop = (expr, name) => new Ast.PhpPropertyAccess(expr, name);
export const recProp = (expr, name) => new Ast.PhpRecordAccess(expr, name);
export const idx = (arr, i) => new Ast.PhpArrayIndex(arr, i);
export const instOf = (expr, cls) => new Ast.PhpInstanceOf(expr, cls);
export const newObj = (cls, args = []) => new Ast.PhpNew(cls, args);
export const if_ = (cond, yes, no = []) => new Ast.PhpIf(cond, yes, no);
export const while_ = (cond, body) => new Ast.PhpWhile(cond, body);
export const label = (name) => new Ast.PhpLabel(name);
export const goto_ = (name) => new Ast.PhpGoto(name);
export const throw_ = (expr) => new Ast.PhpThrow(expr);
export const raw = (code) => new Ast.PhpRaw(code);
export const namedCall = (name, args) => new Ast.PhpNamedCall(name, args);
export const globalVar = (ns, name) =>
  new Ast.PhpGlobalVar(ns == null ? Nothing.value : new Just(Array.isArray(ns) ? ns : [ns]), name);
export const call = (callee, args) => new Ast.PhpCall(callee, args);

const toParam = (p) => (typeof p === 'string' ? { name: p, type_: '' } : p);

export const fn = (identifier, params, body, retType = '') => ({
  identifier,
  expression: new Ast.PhpNativeFunction(identifier, params.map(toParam), retType, body),
});

export const privFn = (identifier, params, body, retType = '') => ({
  identifier,
  expression: new Ast.PhpPrivateFunction(identifier, params.map(toParam), retType, body),
});

export const uncurriedFn = (identifier, params, body, retType = '') => ({
  identifier,
  expression: new Ast.PhpUncurriedFunction(identifier, params.map(toParam), retType, body),
});

export function makePhpFile(namespace, decls, extra = {}) {
  return {
    namespace: Array.isArray(namespace) ? namespace : [namespace],
    rawDecls: [],
    decls,
    imports: [],
    arities: emptyMap,
    ...extra,
  };
}

export function printPhp(file, arities = file.arities ?? emptyMap) {
  return printPhpFile(false)('')(arities)(file);
}

// Build a closed-ADT family map (Map ClassName (Set ClassName)) from arrays of
// mutually exclusive constructor class names.
export function closedAdtMap(families) {
  const entries = [];
  for (const classes of families) {
    const family = setFromFoldable(foldableArray)(ordString)(classes);
    for (const cls of classes) {
      entries.push(new Tuple(cls, family));
    }
  }
  return fromFoldable(ordString)(foldableArray)(entries);
}
