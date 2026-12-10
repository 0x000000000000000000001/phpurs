// Printing deeply nested closures must remain O(N) rather than O(2^depth).
// Regression test for strict-let double evaluation of `directStmts` in
// `curryBodyWithPartial` / `genNativeCurryWithRoot` and `smallInline2` nesting.
import test from 'node:test';
import assert from 'node:assert/strict';
import { empty as emptyMap } from '../../../output/Data.Map/index.js';
import {
  PhpCall,
  PhpFunction,
  PhpInt,
  PhpReturn,
  PhpVar,
} from '../../../output/Phpurs.PhpAst/index.js';
import { printExpr } from '../../../output/Phpurs.Printer/index.js';

const arg = (name) => ({ name, type_: '' });

test('printer linearity: 30-deep nested 1-arg and 2-arg closures print in linear time and size', () => {
  // Build a 30-level nested chain of 1-arg and 2-arg closures (before the fix,
  // this performed 2^30 = 10^9 print calls and hung indefinitely).
  let expr1 = new PhpInt(42);
  for (let d = 0; d < 30; d++) {
    expr1 = new PhpFunction([], [arg(`a_${d}`)], '', [
      new PhpReturn(new PhpCall(new PhpVar(`f_${d}`), [expr1])),
    ]);
  }

  let expr2 = new PhpInt(7);
  for (let d = 0; d < 30; d++) {
    expr2 = new PhpFunction([], [arg(`x_${d}`), arg(`y_${d}`)], '', [
      new PhpReturn(new PhpCall(new PhpVar(`g_${d}`), [expr2])),
    ]);
  }

  const t0 = performance.now();
  const out1 = printExpr(emptyMap)(expr1);
  const out2 = printExpr(emptyMap)(expr2);
  const elapsedMs = performance.now() - t0;

  assert.ok(out1.includes('42'), '1-arg nested closure printed leaf');
  assert.ok(out2.includes('7'), '2-arg nested closure printed leaf');
  assert.ok(out1.length < 30_000, `1-arg nested output stayed linear (${out1.length} bytes)`);
  assert.ok(out2.length < 60_000, `2-arg nested output stayed linear (${out2.length} bytes)`);
  assert.ok(
    elapsedMs < 500,
    `nested closure printing took ${elapsedMs.toFixed(1)} ms (expected < 500 ms)`,
  );
});
