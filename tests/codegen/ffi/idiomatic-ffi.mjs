// Idiomatic PHP FFI (ordinary functions/consts, Effect, EffectFnAff,
// Cancellation/PhpursCancelToken, attributes, typed callbacks) and low-level
// \phpurs_aff* / \phpurs_just* runtime primitives.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { Just, Nothing } from '../../../output/Data.Maybe/index.js';
import { empty, fromFoldable } from '../../../output/Data.Map/index.js';
import { foldableArray } from '../../../output/Data.Foldable/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { genForeignModule } from '../../../output/Phpurs.Foreign/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { sharedRuntime, sharedRuntimeFile } from '../../../output/Phpurs.Printer.Runtime/index.js';
import { spawnCli, temporaryRoot } from '../fixtures/cli.mjs';
import { execPhpCode, withRuntime } from '../fixtures/runtime.mjs';

const int = T.Int.value;
const str = T.String.value;
const unit = T.Unit.value;
const record = (fields) => new T.Record(new T.Row(fields, Nothing.value));
const effectOf = (inner) => new T.ADT('Effect.Effect', ['Effect', 'Effect'], [inner]);
const effectFnOf = (args, ret) =>
  new T.ADT(
    `Effect.Uncurried.EffectFn${args.length}`,
    ['Effect', 'Uncurried', `EffectFn${args.length}`],
    [...args, ret],
  );
const fnUncOf = (args, ret) =>
  new T.ADT(
    `Data.Function.Uncurried.Fn${args.length}`,
    ['Data', 'Function', 'Uncurried', `Fn${args.length}`],
    [...args, ret],
  );
const affOf = (inner) =>
  new T.ADT('Effect.Aff.Compat.EffectFnAff', ['Effect', 'Aff', 'Compat', 'EffectFnAff'], [inner]);
const arrayBuffer = new T.ADT(
  'Data.ArrayBuffer.Types.ArrayBuffer',
  ['Data', 'ArrayBuffer', 'Types', 'ArrayBuffer'],
  [],
);
const uint8 = new T.ADT(
  'Data.ArrayBuffer.Types.Uint8',
  ['Data', 'ArrayBuffer', 'Types', 'Uint8'],
  [],
);
const int32Tag = new T.ADT(
  'Data.ArrayBuffer.Types.Int32',
  ['Data', 'ArrayBuffer', 'Types', 'Int32'],
  [],
);
const arrayViewOf = (tag) =>
  new T.ADT(
    'Data.ArrayBuffer.Types.ArrayView',
    ['Data', 'ArrayBuffer', 'Types', 'ArrayView'],
    [tag],
  );
const uint8Array = arrayViewOf(uint8);
const fnOf = (args, ret) => new T.Func(args, ret);

const mkBindings = (entries) =>
  fromFoldable(T.ordIdent)(foldableArray)(
    entries.map(([name, type]) => new Tuple(name, new Just(type))),
  );

const runPhp = (code) => execPhpCode(code, { raw: true });

const revoltAndAmpStubs = `
namespace Amp {
  interface Cancellation {}
  final class DeferredCancellation implements Cancellation {
    public bool $cancelled = false;
    public $cause = null;
    public function cancel(?\\Throwable $e = null): void {
      $this->cancelled = true;
      $this->cause = $e;
    }
    public function getCancellation(): Cancellation { return $this; }
  }
}
namespace Revolt {
  final class EventLoop {
    public static array $queue = [];
    public static function queue(callable $cb): void { self::$queue[] = $cb; }
    public static function flush(): void {
      while (!empty(self::$queue)) {
        $cb = \\array_shift(self::$queue);
        $cb();
      }
    }
  }
}
`;

function compileIdiomaticDemo() {
  const bindings = mkBindings([
    ['answer', int],
    ['empty', record([new Tuple('k', int)])],
    ['add', fnOf([int, int], int)],
    ['match', fnOf([str, str], int)],
    ['withDefault', fnOf([int], int)],
    ['bump', fnOf([int], effectOf(int))],
    ['sideEffect', effectOf(unit)],
    ['syncAff', fnOf([str], affOf(record([new Tuple('msg', str)])))],
    ['asyncCancelAff', fnOf([str], affOf(str))],
    ['ampCancelAff', fnOf([str], affOf(str))],
    ['unitAff', affOf(unit)],
    ['runEffectCb', fnOf([fnOf([str, int], effectOf(unit))], effectOf(unit))],
    ['runZeroEffectCb', fnOf([effectOf(unit)], effectOf(unit))],
    ['mkClient3', effectFnOf([str, str, str], record([new Tuple('region', str)]))],
    ['onTick2', effectFnOf([int, effectOf(unit)], unit)],
    ['sumUnc2', fnUncOf([int, int], int)],
  ]);

  const source = `<?php
declare(strict_types=1);

namespace My\\Original\\Namespace;

use Amp\\Cancellation as AmpCancel;

// Comments with $exports['nope'] or return [1] must not trigger legacy mode!
const answer = 42;

#[PhpursExport('empty')]
const EMPTY_REC = ['k' => 7];

function helperDouble(int $n): int {
    // Strings with '$exports["x"]' must not trigger legacy mode.
    return $n * 2;
}

function add(int $a, int $b): int {
    return $a + $b;
}

#[PhpursExport('match')]
function matchImpl(string $needle, string $haystack): int {
    return \\str_contains($haystack, $needle) ? 1 : 0;
}

function withDefault(int $a, int $b = 10): int {
    return $a + $b;
}

function bump(int $delta): int {
    $GLOBALS['bump_log'][] = $delta;
    return helperDouble($delta);
}

function sideEffect(): void {
    $GLOBALS['side_runs'] = ($GLOBALS['side_runs'] ?? 0) + 1;
}

function syncAff(string $msg): array {
    if ($msg === 'boom') {
        throw new \\RuntimeException('sync-err');
    }
    return ['msg' => $msg];
}

function asyncCancelAff(\\PhpursCancelToken $cancel, string $tag): string {
    $cancel->onCancel(function() use ($tag) { $GLOBALS['cancelled_tag'] = $tag; });
    return 'done:' . $tag;
}

function ampCancelAff(AmpCancel $cancel, string $tag): string {
    $GLOBALS['amp_cancel_obj'] = $cancel;
    return 'amp:' . $tag;
}

function unitAff(): void {
    $GLOBALS['unit_aff_ran'] = true;
}

function runEffectCb(callable $cb): void {
    $cb('hello', 5);
}

function runZeroEffectCb(callable $cb): void {
    $cb();
}

function mkClient3(string $region, string $key, string $secret): array {
    return ['region' => $region];
}

function onTick2(int $ms, callable $cb): void {
    $GLOBALS['tick_ms'] = $ms;
    $cb();
}

function sumUnc2(int $a, int $b): int {
    return $a + $b;
}
`;

  const ffi = genForeignModule({ moduleName: 'Demo.Idiom', bindings, source });
  assert.deepEqual(ffi.errors, []);
  const file = {
    namespace: ['Demo', 'Idiom'],
    imports: [],
    decls: [],
    rawDecls: [],
    arities: empty,
  };
  return { ffi, file };
}

function runIdiomaticBundle(ffi, file, checks) {
  const code = `<?php
${revoltAndAmpStubs}
namespace {
${sharedRuntime}
$GLOBALS['Data_Unit_unit'] = 1;
$GLOBALS['bump_log'] = [];
function ok($cond, $msg): void { if (!$cond) throw new \\RuntimeException($msg); }
}
${printPhpFile(true)(ffi.code)(ffi.arities)(file)}
namespace {
${checks}
echo "ok\\n";
}
`;
  assert.equal(runPhp(code), 'ok\n');
}

test('runtime primitives: PhpursCancelToken, phpurs_aff*, phpurs_effect/spawn, Maybe/Either', () => {
  const code = `<?php
${revoltAndAmpStubs}
namespace Data\\Maybe {
  final class Data_Maybe_Just { public const TAG = 'Just'; public function __construct(public $value0) {} }
  final class Data_Maybe_Nothing { public const TAG = 'Nothing'; public static $instance; }
  Data_Maybe_Nothing::$instance = new Data_Maybe_Nothing();
}
namespace Data\\Either {
  final class Data_Either_Left { public const TAG = 'Left'; public function __construct(public $value0) {} }
  final class Data_Either_Right { public const TAG = 'Right'; public function __construct(public $value0) {} }
}
namespace {
${sharedRuntime}

function ok($cond, $msg): void { if (!$cond) throw new \\RuntimeException($msg); }

// 1. PhpursCancelToken + Amp bridge
$tok = new \\PhpursCancelToken();
ok(!$tok->isCancelled(), 'fresh token not cancelled');
$tok->throwIfCancelled();
$log = [];
$id1 = $tok->onCancel(function($r) use (&$log) { $log[] = 'a:' . $r; });
$id2 = $tok->onCancel(function($r) use (&$log) { $log[] = 'b:' . $r; });
$tok->offCancel($id2);
$amp = $tok->toAmp();
$tok->cancel('stop');
$tok->cancel('ignored');
ok($tok->isCancelled() && $tok->getReason() === 'stop', 'token cancelled once');
ok($amp->cancelled === true, 'Amp cancellation bridged');
$tok->onCancel(function($r) use (&$log) { $log[] = 'late:' . $r; });
ok($log === ['a:stop', 'late:stop'], 'onCancel before/after + offCancel');
$threw = false;
try { $tok->throwIfCancelled(); } catch (\\RuntimeException $e) { $threw = $e->getMessage() === 'stop'; }
ok($threw, 'throwIfCancelled throws');

// 2. phpurs_aff (async via Revolt, replayable, one-winner cancel)
$runs = 0;
$aff = \\phpurs_aff(function(\\PhpursCancelToken $c) use (&$runs) {
  $runs++;
  if ($runs === 2) throw new \\RuntimeException('fail2');
  return ['run' => $runs];
}, 'phpurs_record');
$res1 = null;
$aff(fn($e) => ok(false, 'no err1'), function($v) use (&$res1) { $res1 = $v; });
ok($res1 === null, 'phpurs_aff queued asynchronously on Revolt');
\\Revolt\\EventLoop::flush();
ok($res1 instanceof \\stdClass && $res1->run === 1, 'phpurs_aff resolves + maps record');

$err2 = null;
$aff(function($e) use (&$err2) { $err2 = $e->getMessage(); }, fn($v) => ok(false, 'no ok2'));
\\Revolt\\EventLoop::flush();
ok($err2 === 'fail2', 'phpurs_aff replays and rejects on Throwable');

$cancelledFlag = false;
$cancellable = \\phpurs_aff(function(\\PhpursCancelToken $c) use (&$cancelledFlag) {
  $c->onCancel(function() use (&$cancelledFlag) { $cancelledFlag = true; });
  return 'too-late';
});
$lateVal = null;
$cancelFn = $cancellable(fn($e) => ok(false, 'no err3'), function($v) use (&$lateVal) { $lateVal = $v; });
$cancelDone = false;
$cancelFn('kill', fn($e) => ok(false, 'no cancel err'), function() use (&$cancelDone) { $cancelDone = true; });
\\Revolt\\EventLoop::flush();
ok($cancelDone && $lateVal === null, 'phpurs_aff cancel suppresses queued run');

// 3. phpurs_aff_sync (runs synchronously without Revolt queue)
$syncRes = null;
$syncAff = \\phpurs_aff_sync(fn() => ['x' => 7], 'phpurs_record');
$syncAff(fn($e) => ok(false, 'no sync err'), function($v) use (&$syncRes) { $syncRes = $v; });
ok($syncRes instanceof \\stdClass && $syncRes->x === 7, 'phpurs_aff_sync immediate resolve');
$syncErr = null;
\\phpurs_aff_sync(function() { throw new \\RuntimeException('syncboom'); })(
  function($e) use (&$syncErr) { $syncErr = $e->getMessage(); },
  fn($v) => ok(false, 'no sync ok')
);
ok($syncErr === 'syncboom', 'phpurs_aff_sync rejects on Throwable');

// 4. phpurs_aff_callback (one-winner + cleanup)
$cleaned = 0;
$resolveRef = null;
$cbAff = \\phpurs_aff_callback(function($resolve, $reject) use (&$resolveRef, &$cleaned) {
  $resolveRef = $resolve;
  return function() use (&$cleaned) { $cleaned++; };
}, 'phpurs_record');
$cbOut = [];
$cbCancel = $cbAff(fn($e) => ok(false, 'no cb err'), function($v) use (&$cbOut) { $cbOut[] = $v; });
$resolveRef(['k' => 9]);
$resolveRef(['k' => 10]);
$cbCancel('late', fn($e) => null, fn() => null);
ok(count($cbOut) === 1 && $cbOut[0]->k === 9 && $cleaned === 0, 'callback one-winner resolve');

$cleaned = 0;
$cbOut = [];
$cbCancel2 = $cbAff(fn($e) => ok(false, 'no cb err2'), function($v) use (&$cbOut) { $cbOut[] = $v; });
$cbCancel2('abort', fn($e) => null, fn() => null);
$cbCancel2('abort-again', fn($e) => null, fn() => null);
$resolveRef(['k' => 99]);
ok($cleaned === 1 && count($cbOut) === 0, 'callback cancel idempotent + suppresses late resolve');

// 5. phpurs_effect & phpurs_spawn
$effRuns = 0;
$eff = \\phpurs_effect(function() use (&$effRuns) { return ++$effRuns; });
ok($effRuns === 0 && $eff() === 1 && $eff() === 2, 'phpurs_effect lazy');
$spawned = false;
\\phpurs_spawn(function() use (&$spawned) { $spawned = true; });
ok(!$spawned, 'phpurs_spawn queued on Revolt');
\\Revolt\\EventLoop::flush();
ok($spawned, 'phpurs_spawn ran on flush');

// 6. Maybe / Either helpers use real Data_Maybe / Data_Either classes
$j = \\phpurs_just(42);
$n = \\phpurs_nothing();
ok($j instanceof \\Data\\Maybe\\Data_Maybe_Just && $j->value0 === 42, 'phpurs_just');
ok($n === \\Data\\Maybe\\Data_Maybe_Nothing::$instance, 'phpurs_nothing');
ok(\\phpurs_to_nullable(\\phpurs_from_nullable('abc')) === 'abc', 'from/to nullable Just');
ok(\\phpurs_to_nullable(\\phpurs_from_nullable(null)) === null, 'from/to nullable Nothing');
ok(\\phpurs_left('e') instanceof \\Data\\Either\\Data_Either_Left, 'phpurs_left');
ok(\\phpurs_right(1) instanceof \\Data\\Either\\Data_Either_Right, 'phpurs_right');

echo "ok\\n";
}
`;
  assert.equal(runPhp(code), 'ok\n');
});

test('legacy $exports adapts EffectFnAff record returns via phpurs_aff_map', () => {
  const bindings = mkBindings([['fetchRec', affOf(record([new Tuple('a', int)]))]]);
  const ffi = genForeignModule({
    moduleName: 'LegacyAff',
    bindings,
    source: `<?php
$exports['fetchRec'] = \\phpurs_aff_sync(fn() => ['a' => 123]);
`,
  });
  assert.deepEqual(ffi.errors, []);
  const file = { namespace: ['LegacyAff'], imports: [], decls: [], rawDecls: [], arities: empty };
  const php = withRuntime(`<?php
${printPhpFile(true)(ffi.code)(ffi.arities)(file)}
namespace LegacyAff {
  $out = null;
  ($GLOBALS['LegacyAff_fetchRec'])(
    function($e) { throw $e; },
    function($v) use (&$out) { $out = $v; }
  );
  if (!($out instanceof \\stdClass) || $out->a !== 123) exit(1);
  echo "ok\\n";
}
`);
  assert.equal(runPhp(php), 'ok\n');
});

test('idiomatic PHP FFI: constants, PhpursExport attributes, pure currying, and lazy Effects', () => {
  const { ffi, file } = compileIdiomaticDemo();
  runIdiomaticBundle(
    ffi,
    file,
    `
  ok($GLOBALS['Demo_Idiom_answer'] === 42, 'const');
  ok($GLOBALS['Demo_Idiom_empty'] instanceof \\stdClass && $GLOBALS['Demo_Idiom_empty']->k === 7, 'const record + PhpursExport');
  ok(($GLOBALS['Demo_Idiom_add'])(3, 4) === 7, 'saturated pure');
  ok(($GLOBALS['Demo_Idiom_add'])(3)(4) === 7, 'curried pure');
  ok(($GLOBALS['Demo_Idiom_match'])('bc', 'abcd') === 1, 'keyword PhpursExport');
  ok(($GLOBALS['Demo_Idiom_withDefault'])(5) === 15, 'default php param');

  $eff = ($GLOBALS['Demo_Idiom_bump'])(6);
  ok($GLOBALS['bump_log'] === [], 'Effect is lazy');
  ok($eff() === 12 && $GLOBALS['bump_log'] === [6], 'Effect executes on demand');
  ok($eff() === 12 && $GLOBALS['bump_log'] === [6, 6], 'Effect replays');
  ok(($GLOBALS['side_runs'] ?? 0) === 0, '0-arg Effect is lazy');
  $u = ($GLOBALS['Demo_Idiom_sideEffect'])();
  ok($u === 1 && $GLOBALS['side_runs'] === 1, 'void Effect returns Data_Unit_unit');
`,
  );
});

test('idiomatic PHP FFI: EffectFnAff Revolt scheduling, Cancellation injection, and void Aff', () => {
  const { ffi, file } = compileIdiomaticDemo();
  assert.ok(ffi.code.includes("'phpurs_record', false)"), 'no-cancel Aff passes static false');
  assert.ok(ffi.code.includes('null, true)'), 'cancellable Aff passes static true');

  runIdiomaticBundle(
    ffi,
    file,
    `
  $syncOut = null;
  (($GLOBALS['Demo_Idiom_syncAff'])('hi'))(
    fn($e) => ok(false, 'unexpected err'),
    function($v) use (&$syncOut) { $syncOut = $v; }
  );
  ok($syncOut === null, 'syncAff queued on Revolt');
  \\Revolt\\EventLoop::flush();
  ok($syncOut instanceof \\stdClass && $syncOut->msg === 'hi', 'syncAff resolved + record adapted');
  $syncErr = null;
  (($GLOBALS['Demo_Idiom_syncAff'])('boom'))(
    function($e) use (&$syncErr) { $syncErr = $e->getMessage(); },
    fn($v) => ok(false, 'unexpected ok')
  );
  \\Revolt\\EventLoop::flush();
  ok($syncErr === 'sync-err', 'syncAff Throwable -> onError');

  $asyncOut = null;
  (($GLOBALS['Demo_Idiom_asyncCancelAff'])('job1'))(
    fn($e) => ok(false, 'no err'),
    function($v) use (&$asyncOut) { $asyncOut = $v; }
  );
  ok($asyncOut === null, 'async queued');
  \\Revolt\\EventLoop::flush();
  ok($asyncOut === 'done:job1', 'async resolved');

  $suppressed = false;
  $canceler = (($GLOBALS['Demo_Idiom_asyncCancelAff'])('job2'))(
    fn($e) => ok(false, 'no err2'),
    function($v) use (&$suppressed) { $suppressed = true; }
  );
  $canceler('stop', fn($e) => null, fn() => null);
  \\Revolt\\EventLoop::flush();
  ok(!$suppressed, 'cancelled queued async Aff does not resolve');

  $ampOut = null;
  (($GLOBALS['Demo_Idiom_ampCancelAff'])('req1'))(
    fn($e) => ok(false, 'no amp err'),
    function($v) use (&$ampOut) { $ampOut = $v; }
  );
  \\Revolt\\EventLoop::flush();
  ok($ampOut === 'amp:req1' && $GLOBALS['amp_cancel_obj'] instanceof \\Amp\\DeferredCancellation, 'Amp Cancellation injected');

  $unitOut = null;
  ($GLOBALS['Demo_Idiom_unitAff'])(
    fn($e) => ok(false, 'no unit err'),
    function($v) use (&$unitOut) { $unitOut = $v; }
  );
  \\Revolt\\EventLoop::flush();
  ok($unitOut === 1 && $GLOBALS['unit_aff_ran'] === true, 'void EffectFnAff returns Data_Unit_unit');
`,
  );
});

test('idiomatic PHP FFI: typed Effect callbacks, uncurried EffectFnN/FnN, and modular mode', (t) => {
  const { ffi, file } = compileIdiomaticDemo();
  runIdiomaticBundle(
    ffi,
    file,
    `
  $cbLog = [];
  (($GLOBALS['Demo_Idiom_runEffectCb'])(function($s, $n) use (&$cbLog) {
    return function() use (&$cbLog, $s, $n) { $cbLog[] = "$s:$n"; };
  }))();
  ok($cbLog === ['hello:5'], 'multi-arg Effect callback auto-executed');

  $zeroRan = false;
  (($GLOBALS['Demo_Idiom_runZeroEffectCb'])(function() use (&$zeroRan) { $zeroRan = true; }))();
  ok($zeroRan, '0-arg Effect callback auto-executed');

  $client = ($GLOBALS['Demo_Idiom_mkClient3'])('eu-west', 'k', 's');
  ok($client instanceof \\stdClass && $client->region === 'eu-west', 'EffectFn3 + record adapt');
  $ticked = false;
  $tickUnit = ($GLOBALS['Demo_Idiom_onTick2'])(50, function(...$args) use (&$ticked) {
    ok($args === [], '0-arg Effect callback receives no extra args');
    $ticked = true;
  });
  ok($ticked && $GLOBALS['tick_ms'] === 50 && $tickUnit === 1, 'EffectFn2 void + Effect callback');
  ok(($GLOBALS['Demo_Idiom_sumUnc2'])(19, 23) === 42, 'Fn2 uncurried');
`,
  );

  const tmpDir = temporaryRoot(t, 'phpurs-idiomatic-');
  fs.writeFileSync(path.join(tmpDir, 'runtime.php'), sharedRuntimeFile);
  const modDir = path.join(tmpDir, 'Demo.Idiom');
  fs.mkdirSync(modDir);
  const modularPhp = printPhpFile(false)(ffi.code)(ffi.arities)(file);
  assert.match(modularPhp, /require_once __DIR__ \. '\/\.\.\/runtime\.php';/);
  assert.match(modularPhp, /namespace Demo\\Idiom\\Ffi \{/);
  fs.writeFileSync(path.join(modDir, 'index.php'), modularPhp);
  const modCheck = spawnSync(
    'php',
    [
      '-d',
      'opcache.enable_cli=0',
      '-r',
      `require ${JSON.stringify(path.join(modDir, 'index.php'))};
       if (($GLOBALS['Demo_Idiom_add'])(20, 22) !== 42) exit(1);
       echo "modular-ok\\n";`,
    ],
    { encoding: 'utf8', timeout: 10000 },
  );
  assert.equal(modCheck.status, 0, modCheck.stdout + modCheck.stderr);
  assert.equal(modCheck.stdout, 'modular-ok\n');
});

test('idiomatic PHP FFI: bracketed namespace and static validation errors', () => {
  const bindings = mkBindings([
    ['inc', fnOf([int], int)],
    ['syncBad', fnOf([str], affOf(str))],
    ['constBad', fnOf([int], int)],
    ['dup', fnOf([int], int)],
    ['missing', fnOf([int], int)],
  ]);

  const goodBracket = genForeignModule({
    moduleName: 'Bracket',
    bindings: mkBindings([['inc', fnOf([int], int)]]),
    source: `<?php
namespace Custom\\Bracket {
  function inc(int $x): int { return $x + 1; }
}
`,
  });
  assert.deepEqual(goodBracket.errors, []);

  const bad = genForeignModule({
    moduleName: 'Bad',
    bindings,
    source: `<?php
function inc(int $x, int $y): int { return $x + $y; }
const constBad = 1;
#[PhpursExport('dup')]
function dupA(int $x): int { return $x; }
#[PhpursExport('dup')]
function dupB(int $x): int { return $x; }
`,
  });
  assert.equal(bad.errors.length, 3, JSON.stringify(bad.errors));
  assert.ok(bad.errors.some((e) => /Bad\.inc: expected 1 parameters, found 2/.test(e)));
  assert.ok(bad.errors.some((e) => /Bad\.constBad: const export cannot accept/.test(e)));
  assert.ok(bad.errors.some((e) => /Bad\.dup: duplicate idiomatic PHP FFI export/.test(e)));
});

test('idiomatic PHP FFI: ArrayBuffer and Uint8Array binary string round-trip (pure, Effect, Aff)', () => {
  const bindings = mkBindings([
    ['rawConst', arrayBuffer],
    ['makeAllBytes', fnOf([unit], arrayBuffer)],
    ['echoAb', fnOf([arrayBuffer], arrayBuffer)],
    ['echoU8', fnOf([uint8Array], uint8Array)],
    ['abToU8', fnOf([arrayBuffer], uint8Array)],
    ['concatBin', fnOf([arrayBuffer, uint8Array], arrayBuffer)],
    ['effAbToU8', fnOf([arrayBuffer], effectOf(uint8Array))],
    ['effU8ToAb', fnOf([uint8Array], effectOf(arrayBuffer))],
    ['effReadAb', effectOf(arrayBuffer)],
    ['effConsumeU8', fnOf([uint8Array], effectOf(unit))],
    ['affHashU8', fnOf([arrayBuffer], affOf(uint8Array))],
    [
      'recPair',
      fnOf(
        [arrayBuffer, uint8Array],
        effectOf(record([new Tuple('ab', arrayBuffer), new Tuple('u8', uint8Array)])),
      ),
    ],
    ['uncXor', fnUncOf([uint8Array, uint8Array], uint8Array)],
    ['nonBinaryView', fnOf([arrayViewOf(int32Tag)], arrayViewOf(int32Tag))],
  ]);

  const source = `<?php
declare(strict_types=1);

const rawConst = "\\x00\\x01\\x7f\\x80\\xfe\\xff\\x00";

function makeAllBytes(mixed $_unit): string {
    $out = '';
    for ($i = 0; $i < 256; $i++) {
        $out .= \\chr($i);
    }
    return $out;
}

function echoAb(string $buf): string { return $buf; }
function echoU8(string $view): string { return $view; }
function abToU8(string $buf): string { return $buf; }
function concatBin(string $a, string $b): string { return $a . $b; }
function effAbToU8(string $buf): string { return $buf; }
function effU8ToAb(string $view): string { return $view; }
function effReadAb(): string { return "\\x00\\x80\\xc0\\xaf\\xfe\\xff\\x00"; }

function effConsumeU8(string $view): void {
    $GLOBALS['consumed_u8'] = $view;
}

function affHashU8(string $buf): string {
    return \\hash('sha256', $buf, true);
}

function recPair(string $ab, string $u8): array {
    return ['ab' => $ab, 'u8' => $u8];
}

function uncXor(string $a, string $b): string {
    return $a ^ $b;
}

function nonBinaryView(mixed $x): mixed { return $x; }
`;

  const ffi = genForeignModule({ moduleName: 'Demo.Binary', bindings, source });
  assert.deepEqual(ffi.errors, []);

  // Generated wrappers use native PHP `string` hints for ArrayBuffer / Uint8Array
  // and never wrap binary payloads in \phpurs_value, while keeping Int32Array untyped.
  assert.match(
    ffi.code,
    /function majDemo_majBinary_echomajAb__phpurs_exact\(string \$v0\): string/,
  );
  assert.match(
    ffi.code,
    /function majDemo_majBinary_echomajU8__phpurs_exact\(string \$v0\): string/,
  );
  assert.match(
    ffi.code,
    /function majDemo_majBinary_abmajTomajU8__phpurs_exact\(string \$v0\): string/,
  );
  assert.match(
    ffi.code,
    /function majDemo_majBinary_effmajAbmajTomajU8__phpurs_exact\(string \$v0\)/,
  );
  assert.match(
    ffi.code,
    /function majDemo_majBinary_effmajU8majTomajAb__phpurs_exact\(string \$v0\)/,
  );
  assert.match(ffi.code, /function majDemo_majBinary_nonmajBinarymajView__phpurs_exact\(\$v0\) \{/);
  assert.ok(!ffi.code.includes('\\phpurs_value('), 'binary types must not call phpurs_value');

  const file = {
    namespace: ['Demo', 'Binary'],
    imports: [],
    decls: [],
    rawDecls: [],
    arities: empty,
  };
  runIdiomaticBundle(
    ffi,
    file,
    `
  $expectedConst = "\\x00\\x01\\x7f\\x80\\xfe\\xff\\x00";
  ok($GLOBALS['Demo_Binary_rawConst'] === $expectedConst && \\strlen($GLOBALS['Demo_Binary_rawConst']) === 7, 'const ArrayBuffer preserves NUL and >0x7f');

  $all256 = ($GLOBALS['Demo_Binary_makeAllBytes'])(1);
  ok(\\strlen($all256) === 256 && \\ord($all256[0]) === 0 && \\ord($all256[127]) === 127 && \\ord($all256[128]) === 128 && \\ord($all256[255]) === 255, 'all 256 byte values intact');
  ok(($GLOBALS['Demo_Binary_echoAb'])($all256) === $all256, 'pure ArrayBuffer round-trip');
  $asU8 = ($GLOBALS['Demo_Binary_abToU8'])($all256);
  ok(($GLOBALS['Demo_Binary_echoU8'])($asU8) === $all256, 'pure Uint8Array round-trip');

  $joined = ($GLOBALS['Demo_Binary_concatBin'])($expectedConst)($all256);
  ok($joined === $expectedConst . $all256 && \\strlen($joined) === 263, 'curried binary concat');

  $effU8 = (($GLOBALS['Demo_Binary_effAbToU8'])($all256))();
  $effAb = (($GLOBALS['Demo_Binary_effU8ToAb'])($effU8))();
  ok($effU8 === $all256 && $effAb === $all256, 'Effect ArrayBuffer <-> Uint8Array round-trip');

  $invalidUtf8 = ($GLOBALS['Demo_Binary_effReadAb'])();
  ok($invalidUtf8 === "\\x00\\x80\\xc0\\xaf\\xfe\\xff\\x00" && \\strlen($invalidUtf8) === 7, '0-arg Effect ArrayBuffer preserves invalid UTF-8 bytes');

  (($GLOBALS['Demo_Binary_effConsumeU8'])($invalidUtf8))();
  ok($GLOBALS['consumed_u8'] === $invalidUtf8, 'void Effect Uint8Array receives exact bytes');

  $digest = null;
  (($GLOBALS['Demo_Binary_affHashU8'])($all256))(
    fn($e) => ok(false, 'unexpected aff err'),
    function($v) use (&$digest) { $digest = $v; }
  );
  \\Revolt\\EventLoop::flush();
  ok($digest === \\hash('sha256', $all256, true) && \\strlen($digest) === 32, 'EffectFnAff returns raw 32-byte SHA-256 digest');

  $pair = (($GLOBALS['Demo_Binary_recPair'])($expectedConst, $all256))();
  ok($pair instanceof \\stdClass && $pair->ab === $expectedConst && $pair->u8 === $all256, 'Record preserves raw binary fields');

  $xored = ($GLOBALS['Demo_Binary_uncXor'])("\\x00\\x80\\xff", "\\xff\\x00\\xaa");
  ok($xored === "\\xff\\x80\\x55", 'Fn2 Uint8Array bitwise xor');

  if (\\function_exists('gzcompress') && \\function_exists('gzuncompress')) {
    $gz = \\gzcompress($all256);
    ok(\\gzuncompress(($GLOBALS['Demo_Binary_echoAb'])($gz)) === $all256, 'direct gzcompress interop');
  }
`,
  );
});

test('idiomatic PHP FFI: end-to-end mu compilation with Data.ArrayBuffer.Types ArrayBuffer and Uint8Array', (t) => {
  const tmp = temporaryRoot(t, 'phpurs-binary-e2e-');
  const srcDir = path.join(tmp, 'src');
  const outDir = path.join(tmp, 'output');
  fs.mkdirSync(path.join(srcDir, 'Data/ArrayBuffer'), { recursive: true });

  fs.writeFileSync(
    path.join(srcDir, 'Data/ArrayBuffer/Types.purs'),
    `module Data.ArrayBuffer.Types where
foreign import data ArrayBuffer :: Type
data ArrayViewType
foreign import data ArrayView :: ArrayViewType -> Type
foreign import data Uint8 :: ArrayViewType
type Uint8Array = ArrayView Uint8
`,
  );

  fs.writeFileSync(
    path.join(srcDir, 'Effect.purs'),
    `module Effect where
foreign import data Effect :: Type -> Type
foreign import bindEffect :: forall a b. Effect a -> (a -> Effect b) -> Effect b
foreign import pureEffect :: forall a. a -> Effect a
`,
  );
  fs.writeFileSync(
    path.join(srcDir, 'Effect.php'),
    `<?php
declare(strict_types=1);
function pureEffect(mixed $a): mixed { return $a; }
function bindEffect(callable $ma, callable $f): mixed { return $f($ma()); }
`,
  );
  fs.writeFileSync(
    path.join(srcDir, 'Main.purs'),
    `module Main where

import Data.ArrayBuffer.Types (ArrayBuffer, Uint8Array)
import Effect (Effect, bindEffect)

data BinaryPair = BinaryPair ArrayBuffer Uint8Array

foreign import makePayload :: Int -> ArrayBuffer
foreign import pureAbToU8 :: ArrayBuffer -> Uint8Array
foreign import pureU8ToAb :: Uint8Array -> ArrayBuffer
foreign import effRoundTripAb :: ArrayBuffer -> Effect ArrayBuffer
foreign import effRoundTripU8 :: Uint8Array -> Effect Uint8Array
foreign import assertBinaryRoundTrip :: ArrayBuffer -> Uint8Array -> Effect Int

wrapPair :: ArrayBuffer -> BinaryPair
wrapPair ab = BinaryPair ab (pureAbToU8 ab)

main :: Effect Int
main =
  let
    raw = makePayload 0
    BinaryPair ab0 u80 = wrapPair raw
  in
    bindEffect (effRoundTripAb (pureU8ToAb u80)) \\ab1 ->
      bindEffect (effRoundTripU8 (pureAbToU8 ab0)) \\u81 ->
        assertBinaryRoundTrip ab1 u81
`,
  );
  fs.writeFileSync(
    path.join(srcDir, 'Main.php'),
    `<?php
declare(strict_types=1);

function makePayload(int $seed): string {
    return \\chr($seed & 0xff) . "\\x00\\x01\\x7f\\x80\\x90\\xc0\\xaf\\xfe\\xff\\x00";
}

function pureAbToU8(string $buf): string { return $buf; }
function pureU8ToAb(string $view): string { return $view; }
function effRoundTripAb(string $buf): string { return $buf; }
function effRoundTripU8(string $view): string { return $view; }

function assertBinaryRoundTrip(string $ab, string $u8): int {
    $expected = "\\x00\\x00\\x01\\x7f\\x80\\x90\\xc0\\xaf\\xfe\\xff\\x00";
    if ($ab !== $expected || $u8 !== $expected) {
        throw new \\RuntimeException('Binary payload corrupted: ' . \\bin2hex($ab) . ' / ' . \\bin2hex($u8));
    }
    echo 'binary-e2e-ok:' . \\strlen($ab) . ':' . \\bin2hex($u8) . "\\n";
    return \\strlen($ab);
}
`,
  );

  const res = spawnCli(
    ['--sources', path.join(srcDir, '**/*.purs'), '--main', 'Main', '--output', outDir],
    { cwd: tmp },
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);

  const mainPhp = fs.readFileSync(path.join(outDir, 'Main/index.php'), 'utf8');
  assert.match(mainPhp, /public string \$value0, public string \$value1/);
  assert.match(
    mainPhp,
    /function majMain_puremajAbmajTomajU8__phpurs_exact\(string \$v0\): string/,
  );
  assert.match(
    mainPhp,
    /function majMain_puremajU8majTomajAb__phpurs_exact\(string \$v0\): string/,
  );

  const execRes = spawnSync(
    'php',
    ['-d', 'opcache.enable_cli=0', path.join(outDir, 'Main/main.mod.php')],
    { encoding: 'utf8', timeout: 10000 },
  );
  assert.equal(execRes.status, 0, execRes.stdout + execRes.stderr);
  assert.equal(execRes.stdout, 'binary-e2e-ok:11:0000017f8090c0affeff00\n');
});
