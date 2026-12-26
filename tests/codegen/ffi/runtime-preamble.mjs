// The module preamble must contain only runtime pieces referenced by the body.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { insert } from '../../../output/Data.Map/index.js';
import { ordString } from '../../../output/Data.Ord/index.js';
import { sharedRuntime } from '../../../output/Phpurs.Printer.Runtime/index.js';
import {
  curryFallback,
  effectMap,
  executeEffect,
  intDiv,
  intMod,
  phpursAbiVersion,
  phpursAffFromOperation,
  phpursApply,
  phpursNonCancellable,
  phpursRecordGet,
  phpursRoot,
  phpursVariantTag,
  phpursVariantValue,
  promise,
  promiseMap,
  record,
  refNew,
  refRead,
  refWrite,
  value,
} from '../../../output/Phpurs.RuntimeNames/index.js';
import { emptyMap, fn, makePhpFile, printPhp, raw, ret, v } from '../fixtures/php-ast-builders.mjs';

test('runtime preamble: shared runtime defines and executes all exported helpers', () => {
  assert.match(sharedRuntime, /define\('PHPURS_ROOT'/);
  for (const name of [
    curryFallback,
    executeEffect,
    intDiv,
    intMod,
    refNew,
    refRead,
    refWrite,
    value,
    record,
    phpursRoot,
    promise,
    promiseMap,
    effectMap,
    phpursAbiVersion,
    phpursAffFromOperation,
    phpursApply,
    phpursNonCancellable,
    phpursRecordGet,
    phpursVariantTag,
    phpursVariantValue,
  ]) {
    assert.match(sharedRuntime, new RegExp(`function ${name}`), `runtime defines ${name}`);
  }

  const helperProbe = `${sharedRuntime}
if (\\phpurs_root() !== __DIR__) exit(20);
if (\\PHPURS_ROOT !== __DIR__) exit(21);
$probeVariant = (object) ['tag' => 'Just', 'value0' => 42];
if (\\phpurs_variant_tag($probeVariant) !== 'Just') exit(22);
if (\\phpurs_variant_value($probeVariant, 0) !== 42) exit(23);
$probeRecord = (object) ['x' => 7];
if (\\phpurs_record_get($probeRecord, 'x') !== 7) exit(24);
if (\\phpurs_abi_version() !== 1 || \\PHPURS_ABI_VERSION !== 1) exit(25);
if (\\phpurs_apply(function($a, $b) { return $a + $b; }, [2, 3]) !== 5) exit(26);
try {
  \\phpurs_apply(function($a) { return $a; }, [1, 2]);
  exit(27);
} catch (\\TypeError $e) {
  if (strpos($e->getMessage(), 'expected 1 arguments') === false) exit(28);
}
$runs = 0;
$aff = \\phpurs_aff_from_operation(function($resolve, $reject) use (&$runs) {
  $runs++;
  $resolve($runs);
  return \\phpurs_non_cancellable();
});
$seen = [];
$aff->then(function($value) use (&$seen) { $seen[] = $value; }, function($error) {});
$aff->then(function($value) use (&$seen) { $seen[] = $value; }, function($error) {});
if ($seen !== [1, 2]) exit(29);
$cancel = \\phpurs_non_cancellable();
$cancel();
$cancel();
$failedValue = null;
$failed = \\phpurs_aff_from_operation(function($resolve, $reject) {
  $reject('boom');
  return \\phpurs_non_cancellable();
});
$failed->then(function($value) {}, function($error) use (&$failedValue) { $failedValue = $error; });
if ($failedValue !== 'boom') exit(30);
$value = \\phpurs_record([
  'a' => 1,
  'b' => ['x' => 2, 'y' => [3, 4]],
  'c' => [['z' => 5]],
  'd' => [],
]);
if (!($value instanceof \\stdClass)) exit(1);
if ($value->a !== 1) exit(2);
if (!($value->b instanceof \\stdClass) || $value->b->x !== 2) exit(3);
if ($value->b->y !== [3, 4]) exit(4);
if (!($value->c[0] instanceof \\stdClass) || $value->c[0]->z !== 5) exit(5);
if ($value->d !== []) exit(6);
$structural = \\phpurs_value(['a' => 1, 'list' => [['b' => 2]]]);
if (!($structural instanceof \\stdClass)) exit(7);
if (!($structural->list[0] instanceof \\stdClass) || $structural->list[0]->b !== 2) exit(8);
$list = \\phpurs_value([['a' => 1]]);
if (!\\is_array($list) || !($list[0] instanceof \\stdClass)) exit(9);
$effectValue = \\phpurs_effect_map(function() { return ['a' => 1]; }, 'phpurs_value')();
if (!($effectValue instanceof \\stdClass) || $effectValue->a !== 1) exit(10);
$captured = null;
$thenable = \\phpurs_promise(function($resolve, $reject) { $resolve(['a' => 1])(); });
$mapped = \\phpurs_promise_map($thenable, 'phpurs_value');
$mapped->then(function($v) use (&$captured) { $captured = $v; return function() {}; }, null);
if (!($captured instanceof \\stdClass) || $captured->a !== 1) exit(11);
$promise = \\phpurs_promise(function($resolve, $reject) {});
if (!($promise instanceof \\PhpursThenable) || !\\is_callable([$promise, 'then'])) exit(12);
class PhpursPromise {
  public $value;
  public function then($ok, $err) { $ok($this->value); return null; }
  public function resolve($value) { $this->value = $value; }
  public function reject($error) {}
}
$native = new \\PhpursPromise();
$native->value = ['a' => 1];
$mappedPromise = \\phpurs_promise_map($native, 'phpurs_value');
if (!($mappedPromise instanceof \\PhpursPromise)) exit(13);
$captured = null;
$mappedPromise->then(function($v) use (&$captured) { $captured = $v; }, null);
if (!($captured instanceof \\stdClass) || $captured->a !== 1) exit(14);
echo "ok\\n";
`;
  const probe = spawnSync('php', ['-d', 'opcache.enable_cli=0', '-r', helperProbe], {
    encoding: 'utf8',
    timeout: 10000,
  });
  assert.equal(probe.status, 0, probe.stdout + probe.stderr);
  assert.equal(probe.stdout, 'ok\n');
});

test('runtime preamble: emits selective runtime require and data classes only when referenced', () => {
  const render = (decls, arities = emptyMap) =>
    printPhp(makePhpFile('Demo', decls, { arities }), arities);
  const fnDecl = fn('Demo_fn', ['x'], [ret(v('x'))]);
  const arities = insert(ordString)('Demo_fn')(1)(emptyMap);
  const rawDecl = (text) => ({ identifier: 'Demo_raw', expression: raw(text) });

  const emptyPhp = render([]);
  assert.doesNotMatch(emptyPhp, /Phpurs_Data/);
  assert.doesNotMatch(emptyPhp, /runtime\.php/);
  assert.doesNotMatch(emptyPhp, /phpurs_curry_fallback/);
  assert.doesNotMatch(emptyPhp, /phpurs_execute_effect/);
  assert.doesNotMatch(emptyPhp, /phpurs_ref_new/);

  const nativePhp = render([fnDecl], arities);
  assert.match(nativePhp, /require_once __DIR__ \. '\/\.\.\/runtime\.php';/);
  assert.match(nativePhp, /\\phpurs_curry_fallback/);
  assert.doesNotMatch(nativePhp, /function phpurs_curry_fallback/);
  assert.doesNotMatch(nativePhp, /Phpurs_Data/);
  assert.doesNotMatch(nativePhp, /function phpurs_execute_effect/);
  assert.doesNotMatch(nativePhp, /function phpurs_ref_new/);

  for (const [snippet, helper] of [
    ['\\phpurs_execute_effect(null)', 'phpurs_execute_effect'],
    ['\\phpurs_ref_new(1)', 'phpurs_ref_new'],
    ['\\phpurs_record(["a" => 1])', 'phpurs_record'],
    ['\\phpurs_promise($executor)', 'phpurs_promise'],
    ['\\phpurs_value($value)', 'phpurs_value'],
  ]) {
    const out = render([rawDecl(snippet)]);
    assert.match(out, /require_once __DIR__ \. '\/\.\.\/runtime\.php';/);
    assert.match(out, new RegExp(`\\\\${helper}`));
    assert.doesNotMatch(out, new RegExp(`function ${helper}`));
  }

  const mapsPhp = render([
    rawDecl('\\phpurs_promise_map($p, "phpurs_value"); \\phpurs_effect_map($e, "phpurs_value")'),
  ]);
  assert.match(mapsPhp, /require_once __DIR__ \. '\/\.\.\/runtime\.php';/);
  assert.match(mapsPhp, /\\phpurs_promise_map/);
  assert.match(mapsPhp, /\\phpurs_effect_map/);
  assert.doesNotMatch(mapsPhp, /function phpurs_promise_map/);
  assert.doesNotMatch(mapsPhp, /function phpurs_effect_map/);

  const dataPhp = render([rawDecl('new \\Demo\\Phpurs_Data2("x", null)')]);
  assert.match(dataPhp, /class Phpurs_Data0/);
  assert.match(dataPhp, /class Phpurs_Data12/);
});

test('entry point: honors Node.Process.getExitCodeImpl on normal return', async () => {
  const { Nothing } = await import('../../../output/Data.Maybe/index.js');
  const { printBundleEntryPoint } =
    await import('../../../output/Phpurs.Printer.EntryPoint/index.js');
  const entry = printBundleEntryPoint({
    mainModule: 'Demo',
    outputDir: 'output',
    cwd: '/tmp',
    autoloadPath: Nothing.value,
    arities: emptyMap,
  });
  const script = `<?php
namespace Node\\Process {
  function getExitCodeImpl(): ?int { return 7; }
}
namespace {
  $GLOBALS['Demo_main'] = function () { echo "ran\\n"; };
}
${entry}
`;
  const run = spawnSync('php', ['-d', 'opcache.enable_cli=0'], {
    input: script,
    encoding: 'utf8',
    timeout: 10000,
  });
  assert.equal(run.status, 7, run.stdout + run.stderr);
  assert.equal(run.stdout, 'ran\n');
});

test('entry point: uncaught exception exits 1 even after Node.Process.setExitCode', async () => {
  const { Nothing } = await import('../../../output/Data.Maybe/index.js');
  const { printBundleEntryPoint } =
    await import('../../../output/Phpurs.Printer.EntryPoint/index.js');
  const entry = printBundleEntryPoint({
    mainModule: 'Demo',
    outputDir: 'output',
    cwd: '/tmp',
    autoloadPath: Nothing.value,
    arities: emptyMap,
  });
  assert.match(entry, /\$GLOBALS\['__phpurs_fatal_exit'\] = true;\s*exit\(1\);/);

  const processStub = `
namespace Node\\Process {
  function explicitExitState(?bool $next = null): bool {
    static $explicit = false;
    if ($next !== null) { $explicit = $next; }
    return $explicit;
  }
  function exitCodeState(?int $next = null, bool $update = false): ?int {
    static $exitCode = null;
    if ($update) { $exitCode = $next; }
    return $exitCode;
  }
  function abortImpl(): \\Closure {
    return static function (): never { explicitExitState(true); exit(1); };
  }
  function exitImpl(int $code): never {
    explicitExitState(true);
    exit($code);
  }
  function setExitCodeImpl(int $code): void {
    static $registered = false;
    exitCodeState($code, true);
    if (!$registered) {
      $registered = true;
      \\register_shutdown_function(static function (): void {
        if (empty($GLOBALS['__phpurs_fatal_exit']) && !explicitExitState() && \\error_get_last() === null) {
          $pending = exitCodeState();
          if ($pending !== null) { exit($pending); }
        }
      });
    }
  }
  function getExitCodeImpl(): ?int { return exitCodeState(); }
}
`;

  const cases = [
    {
      name: 'setExitCode 0 + uncaught exception exits 1',
      body: '\\Node\\Process\\setExitCodeImpl(0); throw new \\RuntimeException("boom");',
      expectedStatus: 1,
      expectFatal: true,
    },
    {
      name: 'setExitCode 7 + uncaught exception exits 1',
      body: '\\Node\\Process\\setExitCodeImpl(7); throw new \\RuntimeException("boom");',
      expectedStatus: 1,
      expectFatal: true,
    },
    {
      name: 'setExitCode 0 + normal return exits 0',
      body: '\\Node\\Process\\setExitCodeImpl(0);',
      expectedStatus: 0,
      expectFatal: false,
    },
    {
      name: 'setExitCode 7 + caught exception + normal return exits 7',
      body: '\\Node\\Process\\setExitCodeImpl(7); try { throw new \\RuntimeException("ok"); } catch (\\Throwable $e) {}',
      expectedStatus: 7,
      expectFatal: false,
    },
    {
      name: 'setExitCode 7 + exitImpl(3) exits 3',
      body: '\\Node\\Process\\setExitCodeImpl(7); \\Node\\Process\\exitImpl(3);',
      expectedStatus: 3,
      expectFatal: false,
    },
    {
      name: 'setExitCode 0 + abort exits 1',
      body: '\\Node\\Process\\setExitCodeImpl(0); (\\Node\\Process\\abortImpl())();',
      expectedStatus: 1,
      expectFatal: false,
    },
  ];

  for (const c of cases) {
    const script = `<?php\n${processStub}\nnamespace {\n  $GLOBALS['Demo_main'] = function () { ${c.body} };\n}\n${entry}\n`;
    const run = spawnSync('php', ['-d', 'opcache.enable_cli=0'], {
      input: script,
      encoding: 'utf8',
      timeout: 10000,
    });
    assert.equal(run.status, c.expectedStatus, `${c.name}: ${run.stdout}${run.stderr}`);
    if (c.expectFatal) {
      assert.match(run.stdout, /FATAL: boom/, c.name);
    }
  }
});
