// Regression tests for Phpurs.PhpPass.BranchClean.DeadSlots:
// - Write-only `$__tN` branch slots with pure RHS (`null`, `Data.Unit.unit`) are dropped
// - Side-effecting RHS calls assigned to dead `$__tN` are preserved as bare statements
// - Cascading `$__tOuter = $__tInner` dead chains collapse cleanly
// - `if (c) { ...; goto end_branch_N; } else... end_branch_N:;` structures into `if/else`
// - Live `$__tN` slots remain intact across multi-type payloads.
import assert from 'node:assert/strict';
import test from 'node:test';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import { execPhpWithRuntime } from '../fixtures/runtime.mjs';
import {
  v,
  int,
  str,
  nil,
  bin,
  assign,
  assignExpr,
  ret,
  prop,
  if_,
  label,
  goto_,
  raw,
  globalVar,
  namedCall,
  privFn,
  emptyMap,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

const unitVal = globalVar(['Data', 'Unit'], 'unit');

test('DeadSlots: drops write-only $__tN slots, keeps side-effect calls, and structures if/else', () => {
  const pushHelper = privFn(
    'push_tag',
    ['out', 'tag'],
    [assignExpr(raw("($out)->{'value'}[]"), v('tag')), ret(unitVal)],
  );

  // Typical `when` + nested 3-way statement branch with dead $__t1/$__t2/$__t3 slots.
  const emitTags = privFn(
    'emit_tags',
    ['out', 'k'],
    [
      assign('__t1', nil),
      if_(bin('>', v('k'), int(0)), [
        assignExpr(raw("($out)->{'value'}[]"), str('pos')),
        assign('__t1', unitVal),
        goto_('end_branch_1'),
      ]),
      assign('__t1', unitVal),
      label('end_branch_1'),
      assign('__t2', nil),
      if_(bin('===', v('k'), int(1)), [
        assign('__t2', namedCall('\\DeadDemo\\push_tag', [v('out'), str('one')])),
        goto_('end_branch_2'),
      ]),
      assign('__t3', nil),
      if_(bin('===', v('k'), int(2)), [
        assign('__t3', namedCall('\\DeadDemo\\push_tag', [v('out'), str('two')])),
        goto_('end_branch_3'),
      ]),
      assign('__t3', namedCall('\\DeadDemo\\push_tag', [v('out'), str('other')])),
      label('end_branch_3'),
      assign('__t2', v('__t3')),
      label('end_branch_2'),
      ret(prop(v('out'), 'value')),
    ],
  );

  // Live $__t10 read at return must stay intact.
  const liveSlot = privFn(
    'live_slot',
    ['x'],
    [
      assign('__t10', nil),
      if_(bin('===', v('x'), int(0)), [assign('__t10', str('zero')), goto_('end_branch_10')]),
      if_(bin('===', v('x'), int(1)), [assign('__t10', str('one')), goto_('end_branch_10')]),
      assign('__t10', str('many')),
      label('end_branch_10'),
      ret(v('__t10')),
    ],
  );

  const file = BranchClean.optimize(emptyMap)(
    makePhpFile('DeadDemo', [pushHelper, emitTags, liveSlot]),
  );
  const php = printPhp(file);

  const emitSlice = php.slice(
    php.indexOf('function emit_tags('),
    php.indexOf('function live_slot('),
  );
  assert.doesNotMatch(emitSlice, /\$__t[123]\b/, 'dead branch slots eliminated');
  assert.doesNotMatch(emitSlice, /Data_Unit_unit/, 'dead unit lookups eliminated');
  assert.doesNotMatch(emitSlice, /goto end_branch_/, 'end_branch gotos structured to if/else');
  assert.doesNotMatch(emitSlice, /end_branch_\d+:/, 'end_branch labels removed');
  assert.match(emitSlice, /switch \(\$k\)/, 'structured 3-way branch lowers cleanly to switch');

  const out = execPhpWithRuntime(
    php,
    `
$GLOBALS['Data_Unit_unit'] = 1;
$a = (object)['value' => []];
$b = (object)['value' => []];
$c = (object)['value' => []];
echo json_encode([
  \\DeadDemo\\emit_tags($a, 1),
  \\DeadDemo\\emit_tags($b, 2),
  \\DeadDemo\\emit_tags($c, 0),
  \\DeadDemo\\live_slot(0),
  \\DeadDemo\\live_slot(1),
  \\DeadDemo\\live_slot(9),
]);
`,
  );
  assert.equal(out, '[["pos","one"],["pos","two"],["other"],"zero","one","many"]');
});
