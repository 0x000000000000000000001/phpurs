// Unary operators are typed AST nodes, not binary operators with an empty
// `PhpRaw` left operand. Traversal and printing must agree on that shape.
import test from 'node:test';
import assert from 'node:assert/strict';
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import { PhpBinOp, PhpInt, PhpUnaryOp, PhpVar } from '../../../output/Phpurs.PhpAst/index.js';
import { children, mapChildren } from '../../../output/Phpurs.PhpAst.Traversal/index.js';
import { translateOperator1 } from '../../../output/Phpurs.CodeGen.Operators/index.js';
import { printExpr } from '../../../output/Phpurs.Printer/index.js';

const x = new PhpVar('x_0');
const cases = [
  ['OpBooleanNot', '( ! $x_0)'],
  ['OpIntBitNot', '( ~ $x_0)'],
  ['OpNumberNegate', '( - $x_0)'],
];

test('unary operators: construct typed PhpUnaryOp nodes that traverse and print cleanly', () => {
  for (const [operator, printed] of cases) {
    const expr = translateOperator1(S[operator].value)(x);
    assert.ok(expr instanceof PhpUnaryOp, `${operator} builds a PhpUnaryOp`);
    assert.equal(expr.value1, x, `${operator} keeps its operand`);
    assert.equal(printExpr(emptyMap)(expr), printed, `${operator} prints its historical spelling`);
    assert.deepEqual(children(expr), [x], `${operator} exposes exactly one child`);

    const mapped = mapChildren((child) => (child === x ? new PhpInt(7) : child))(expr);
    assert.ok(mapped instanceof PhpUnaryOp, `${operator} maps back to a PhpUnaryOp`);
    assert.equal(printExpr(emptyMap)(mapped), printed.replace('$x_0', '7'));
  }

  // OpIntNegate wraps PhpUnaryOp "-" in signed 32-bit shifts so -(-2147483648) stays Int32.
  const intNeg = translateOperator1(S.OpIntNegate.value)(x);
  assert.ok(intNeg instanceof PhpBinOp && intNeg.value0 === '>>', 'OpIntNegate wraps in >> 32');
  assert.ok(
    intNeg.value1 instanceof PhpBinOp && intNeg.value1.value0 === '<<',
    'OpIntNegate wraps in << 32',
  );
  const innerNeg = intNeg.value1.value1;
  assert.ok(innerNeg instanceof PhpUnaryOp && innerNeg.value0 === '-', 'inner node is PhpUnaryOp');
  assert.equal(innerNeg.value1, x, 'OpIntNegate keeps its operand');
  assert.equal(printExpr(emptyMap)(intNeg), '((( - $x_0) << 32) >> 32)');
  assert.deepEqual(children(innerNeg), [x]);
  const mappedInner = mapChildren((child) => (child === x ? new PhpInt(7) : child))(innerNeg);
  assert.ok(mappedInner instanceof PhpUnaryOp);
  assert.equal(printExpr(emptyMap)(mappedInner), '( - 7)');
});
