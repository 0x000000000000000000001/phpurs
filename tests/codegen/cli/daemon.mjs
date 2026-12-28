// End-to-end tests for the opt-in persistent build daemon (`--daemon`, `PHPURS_DAEMON=1`,
// `phpurs daemon start|stop|status`): lifecycle, invalidation, byte-for-byte parity vs cold
// CLI builds, LRU workspace cap, idle auto-shutdown, and transparent JS host fallback.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { runPhp, spawnCli, temporaryRoot } from '../fixtures/cli.mjs';

const ROOT = resolve(fileURLToPath(new URL('../../..', import.meta.url)));
const JS_BIN = join(ROOT, 'bin', 'phpurs.js');
const NATIVE_BIN = process.env.PHPURS_DAEMON_TEST_BIN || join(ROOT, 'bin', 'phpurs-native');

function runNative(args, cwd, extraEnv = {}) {
  return spawnSync(NATIVE_BIN, args, {
    cwd,
    encoding: 'utf8',
    timeout: 60_000,
    env: { ...process.env, ...extraEnv },
  });
}

function runPhpOk(cwd, file) {
  const res = runPhp(cwd, file);
  assert.equal(res.status, 0, res.stdout + res.stderr);
  return res.stdout;
}

function collectEmittedFiles(dir, prefix = '') {
  const out = new Map();
  if (!existsSync(dir)) return out;
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    if (ent.name.startsWith('.')) continue;
    const rel = prefix ? `${prefix}/${ent.name}` : ent.name;
    const full = join(dir, ent.name);
    if (ent.isDirectory()) {
      for (const [k, v] of collectEmittedFiles(full, rel)) out.set(k, v);
    } else if (ent.isFile()) {
      out.set(rel, readFileSync(full));
    }
  }
  return out;
}

function assertOutputParity(dirA, dirB, label) {
  const mapA = collectEmittedFiles(dirA);
  const mapB = collectEmittedFiles(dirB);
  const keysA = [...mapA.keys()].sort();
  const keysB = [...mapB.keys()].sort();
  assert.deepEqual(keysA, keysB, `${label}: emitted file list mismatch`);
  for (const k of keysA) {
    assert.ok(mapA.get(k).equals(mapB.get(k)), `${label}: byte mismatch in ${k}`);
  }
}

function writeSource(filePath, content, bumpSec = 0) {
  writeFileSync(filePath, content, 'utf8');
  if (bumpSec > 0) {
    const t = Date.now() / 1000 + bumpSec;
    utimesSync(filePath, t, t);
  }
}

// Self-contained multi-module PureScript + idiomatic PHP 8 fixture exercising
// Int, Number (-0.0, +Inf, NaN), String, Boolean, Record, ADT, newtype, and FFI.
function createFixtureProject(baseDir) {
  mkdirSync(join(baseDir, 'src'), { recursive: true });
  writeSource(
    join(baseDir, 'spago.yaml'),
    ['package:', '  name: daemon-fixture', '  dependencies: []', ''].join('\n'),
  );
  writeSource(
    join(baseDir, 'src', 'NativeFfi.php'),
    [
      '<?php',
      'declare(strict_types=1);',
      '',
      'function tagValue(string $s): string { return "[ffi:{$s}]"; }',
      'function concatStr(string $a, string $b): string { return $a . $b; }',
      'function showInt(int $n): string { return (string)$n; }',
      'function showBool(bool $b): string { return $b ? "true" : "false"; }',
      'function showNum(float $x): string {',
      '    if (is_nan($x)) return "NaN";',
      '    if (is_infinite($x)) return $x > 0 ? "Inf" : "-Inf";',
      '    if ($x == 0.0) return (fdiv(1.0, $x) < 0.0) ? "-0.0" : "0.0";',
      '    return (string)$x;',
      '}',
      'function divNum(float $a, float $b): float { return fdiv($a, $b); }',
      'function negNum(float $x): float { return -$x; }',
      'function gtNum(float $a, float $b): bool { return $a > $b; }',
      'function eqNum(float $a, float $b): bool { return $a === $b; }',
      'function printLine(string $s): void { echo $s . PHP_EOL; }',
      'function seqEff(callable $a, callable $b): void { $a(); $b(); }',
      '',
    ].join('\n'),
  );
  writeSource(
    join(baseDir, 'src', 'NativeFfi.purs'),
    [
      'module NativeFfi where',
      '',
      'foreign import data Effect :: Type -> Type',
      'data Unit = Unit',
      '',
      'foreign import tagValue :: String -> String',
      'foreign import concatStr :: String -> String -> String',
      'foreign import showInt :: Int -> String',
      'foreign import showBool :: Boolean -> String',
      'foreign import showNum :: Number -> String',
      'foreign import divNum :: Number -> Number -> Number',
      'foreign import negNum :: Number -> Number',
      'foreign import gtNum :: Number -> Number -> Boolean',
      'foreign import eqNum :: Number -> Number -> Boolean',
      'foreign import printLine :: String -> Effect Unit',
      'foreign import seqEff :: Effect Unit -> Effect Unit -> Effect Unit',
      '',
    ].join('\n'),
  );
  writeSource(
    join(baseDir, 'src', 'Util.purs'),
    [
      'module Util (Payload(..), Wrap(..), renderPayload) where',
      '',
      'import NativeFfi (concatStr, showBool, showInt, showNum, tagValue)',
      '',
      'newtype Wrap = Wrap Int',
      'data Payload = PNum Number | PRec { label :: String, ok :: Boolean, count :: Wrap }',
      '',
      'renderPayload :: Payload -> String',
      'renderPayload (PNum x) = tagValue (showNum x)',
      'renderPayload (PRec r) = case r.count of',
      '  Wrap n -> tagValue (concatStr r.label (concatStr ":" (concatStr (showBool r.ok) (concatStr ":" (showInt n)))))',
      '',
    ].join('\n'),
  );
  writeSource(
    join(baseDir, 'src', 'Main.purs'),
    [
      'module Main (main) where',
      '',
      'import NativeFfi (Effect, Unit, concatStr, divNum, eqNum, gtNum, negNum, printLine, seqEff, showBool)',
      'import Util (Payload(..), Wrap(..), renderPayload)',
      '',
      'negZero :: Number',
      'negZero = negNum 0.0',
      '',
      'posInf :: Number',
      'posInf = divNum 1.0 0.0',
      '',
      'nanVal :: Number',
      'nanVal = divNum 0.0 0.0',
      '',
      'main :: Effect Unit',
      'main = seqEff',
      '  (printLine (renderPayload (PRec { label: "v1", ok: true, count: Wrap 42 })))',
      '  (printLine (concatStr (renderPayload (PNum negZero)) (concatStr "|" (concatStr (showBool (gtNum posInf 100.0)) (concatStr "|" (showBool (eqNum nanVal nanVal)))))))',
      '',
    ].join('\n'),
  );
}

test('daemon: JS host falls back transparently on --daemon and reports clear error on subcommand', (t) => {
  const work = temporaryRoot(t, 'phpurs-daemon-js-');
  createFixtureProject(work);

  const st = spawnCli(['daemon', 'status'], { cli: JS_BIN, cwd: work });
  assert.notEqual(st.status, 0);
  assert.match(st.stderr, /phpurs-native/);

  const build = spawnCli(['--daemon', '--dev', '--main', 'Main', '-q'], {
    cli: JS_BIN,
    cwd: work,
  });
  assert.equal(build.status, 0, build.stdout + build.stderr);
  assert.equal(
    runPhpOk(work, 'output/Main/main.mod.php'),
    '[ffi:v1:true:42]\n[ffi:-0.0]|true|false\n',
  );
});

test(
  'daemon: native lifecycle, invalidation, byte-exact parity, LRU cap, and idle shutdown',
  { skip: !existsSync(NATIVE_BIN) || process.platform === 'win32' },
  () => {
    const work = mkdtempSync(join(tmpdir(), 'phpurs-daemon-test-'));
    const sock = join(work, 'd.sock');
    const autoSock = join(work, 'auto.sock');
    try {
      createFixtureProject(work);
      const dOut = join(work, 'out-daemon');
      const cOut = join(work, 'out-cold');
      const daemonFlags = ['--daemon', '--socket', sock, '--main', 'Main', '--output', dOut, '-q'];
      const coldFlags = ['--no-cache', '--main', 'Main', '--output', cOut, '-q'];

      // 1. Lifecycle: status (stopped) -> start -> start (idempotent) -> status (running)
      const st0 = runNative(['daemon', 'status', '--socket', sock], work);
      assert.notEqual(st0.status, 0, 'status before start must exit non-zero');

      const start1 = runNative(['daemon', 'start', '--socket', sock], work);
      assert.equal(start1.status, 0, start1.stderr);
      assert.match(start1.stdout, /started/);

      const start2 = runNative(['daemon', 'start', '--socket', sock], work);
      assert.equal(start2.status, 0, start2.stderr);
      assert.match(start2.stdout, /already running/);

      const st1 = runNative(['daemon', 'status', '--socket', sock], work);
      assert.equal(st1.status, 0, st1.stderr);
      assert.match(st1.stdout, /running/);

      // 2. Initial --dev build via daemon vs cold CLI byte-exact parity
      const b1 = runNative(['--dev', ...daemonFlags], work);
      assert.equal(b1.status, 0, b1.stderr);
      const c1 = runNative(['--dev', ...coldFlags], work);
      assert.equal(c1.status, 0, c1.stderr);
      assertOutputParity(dOut, cOut, 'initial dev build');
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        '[ffi:v1:true:42]\n[ffi:-0.0]|true|false\n',
      );

      // 3. No-op build via daemon (must stay byte-identical)
      const bNoop = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bNoop.status, 0, bNoop.stderr);
      assertOutputParity(dOut, cOut, 'dev no-op');

      // 4. 1-file literal edit in Main.purs
      const mainPath = join(work, 'src', 'Main.purs');
      writeSource(mainPath, readFileSync(mainPath, 'utf8').replace('"v1"', '"v2"'), 2);
      const bEdit = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bEdit.status, 0, bEdit.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cEdit = runNative(['--dev', ...coldFlags], work);
      assert.equal(cEdit.status, 0, cEdit.stderr);
      assertOutputParity(dOut, cOut, '1-file literal edit');
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        '[ffi:v2:true:42]\n[ffi:-0.0]|true|false\n',
      );

      // 5. PHP FFI edit invalidation
      const ffiPath = join(work, 'src', 'NativeFfi.php');
      writeSource(
        ffiPath,
        readFileSync(ffiPath, 'utf8').replace('"[ffi:{$s}]"', '"<ffi:{$s}>"'),
        4,
      );
      const bFfi = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bFfi.status, 0, bFfi.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cFfi = runNative(['--dev', ...coldFlags], work);
      assert.equal(cFfi.status, 0, cFfi.stderr);
      assertOutputParity(dOut, cOut, 'PHP FFI edit');
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        '<ffi:v2:true:42>\n<ffi:-0.0>|true|false\n',
      );

      // 6. Structural interface change in Util.purs
      const utilPath = join(work, 'src', 'Util.purs');
      const origUtil = readFileSync(utilPath, 'utf8');
      writeSource(
        utilPath,
        origUtil
          .replace(
            'module Util (Payload(..), Wrap(..), renderPayload)',
            'module Util (Payload(..), Wrap(..), renderPayload, extraTag)',
          )
          .replace(
            'renderPayload (PNum x) = tagValue (showNum x)',
            'extraTag :: String\nextraTag = "E"\nrenderPayload (PNum x) = tagValue (concatStr (showNum x) extraTag)',
          ),
        5,
      );
      const bStruct = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bStruct.status, 0, bStruct.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cStruct = runNative(['--dev', ...coldFlags], work);
      assert.equal(cStruct.status, 0, cStruct.stderr);
      assertOutputParity(dOut, cOut, 'structural interface change in Util.purs');
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        '<ffi:v2:true:42>\n<ffi:-0.0E>|true|false\n',
      );

      // 7. Adding a brand-new module in src/
      const extraPath = join(work, 'src', 'Extra.purs');
      const mainBeforeExtra = readFileSync(mainPath, 'utf8');
      writeSource(extraPath, 'module Extra (suffix) where\nsuffix :: String\nsuffix = "!"\n', 6);
      writeSource(
        mainPath,
        mainBeforeExtra
          .replace('import Util', 'import Extra (suffix)\nimport Util')
          .replace('"v2"', '(concatStr "v2" suffix)'),
        6,
      );
      const bNewMod = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bNewMod.status, 0, bNewMod.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cNewMod = runNative(['--dev', ...coldFlags], work);
      assert.equal(cNewMod.status, 0, cNewMod.stderr);
      assertOutputParity(dOut, cOut, 'adding new module Extra.purs');
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        '<ffi:v2!:true:42>\n<ffi:-0.0E>|true|false\n',
      );

      // 8. Removing a module (must clean obsolete Extra/index.php and match cold output)
      unlinkSync(extraPath);
      writeSource(mainPath, mainBeforeExtra, 7);
      const bDelMod = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bDelMod.status, 0, bDelMod.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cDelMod = runNative(['--dev', ...coldFlags], work);
      assert.equal(cDelMod.status, 0, cDelMod.stderr);
      assertOutputParity(dOut, cOut, 'removing module Extra.purs');
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        '<ffi:v2:true:42>\n<ffi:-0.0E>|true|false\n',
      );

      // 9. Compile error propagation + recovery
      const curUtil = readFileSync(utilPath, 'utf8');
      writeSource(utilPath, curUtil + '\nbad :: Int\nbad = "not-an-int"\n', 8);
      const bErr = runNative(['--dev', ...daemonFlags], work);
      assert.notEqual(bErr.status, 0, 'type error must fail via daemon');
      assert.ok(bErr.stderr.length > 0, 'type error must emit diagnostics on stderr');
      writeSource(utilPath, curUtil, 10);
      const bRec = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bRec.status, 0, bRec.stderr);
      assertOutputParity(dOut, cOut, 'recovery after compile error');

      // 10. Mode toggle --dev -> --release -> --release no-op -> --dev in same output dir
      const bRel = runNative(['--release', ...daemonFlags], work);
      assert.equal(bRel.status, 0, bRel.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cRel = runNative(['--release', ...coldFlags], work);
      assert.equal(cRel.status, 0, cRel.stderr);
      assertOutputParity(dOut, cOut, 'switch to --release');

      const bRelNoop = runNative(['--release', ...daemonFlags], work);
      assert.equal(bRelNoop.status, 0, bRelNoop.stderr);
      assertOutputParity(dOut, cOut, '--release no-op');

      // Also verify --bundle parity in release mode
      const bBun = runNative(['--release', '--bundle', ...daemonFlags], work);
      assert.equal(bBun.status, 0, bBun.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cBun = runNative(['--release', '--bundle', ...coldFlags], work);
      assert.equal(cBun.status, 0, cBun.stderr);
      assertOutputParity(dOut, cOut, '--release --bundle');
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.bundle.php')),
        '<ffi:v2:true:42>\n<ffi:-0.0E>|true|false\n',
      );

      const bBackDev = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bBackDev.status, 0, bBackDev.stderr);
      // Note: bundle family is preserved when running modular-only; compare modular files cleanly
      rmSync(join(dOut, 'Main', 'main.bundle.php'), { force: true });
      rmSync(cOut, { recursive: true, force: true });
      const cBackDev = runNative(['--dev', ...coldFlags], work);
      assert.equal(cBackDev.status, 0, cBackDev.stderr);
      assertOutputParity(dOut, cOut, 'switch back to --dev');

      // 11. External rm -rf output recovery (zero stale CREATED_DIRS / PACK_CACHE / WarmMuCache)
      rmSync(dOut, { recursive: true, force: true });
      const bClean = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bClean.status, 0, bClean.stderr);
      assertOutputParity(dOut, cOut, 'recovery after external rm -rf output');

      // 11b. --json-errors stdout replay on daemon no-op hit
      const bJson1 = runNative(['--dev', '--json-errors', ...daemonFlags], work);
      assert.equal(bJson1.status, 0, bJson1.stderr);
      const parsedJson1 = JSON.parse(bJson1.stdout.trim());
      assert.deepEqual(parsedJson1.errors, []);
      const bJson2 = runNative(['--dev', '--json-errors', ...daemonFlags], work);
      assert.equal(bJson2.status, 0, bJson2.stderr);
      assert.equal(bJson2.stdout, bJson1.stdout, '--json-errors no-op must replay identical JSON');

      // 11b2. --verbose build must not pollute a subsequent non-verbose no-op reply
      const verboseFlags = ['--daemon', '--socket', sock, '--main', 'Main', '--output', dOut];
      const bVerb = runNative(['--dev', '--verbose', ...verboseFlags], work);
      assert.equal(bVerb.status, 0, bVerb.stderr);
      assert.match(bVerb.stderr, /\[phpurs\] mu frontend:/);
      const bNormal = runNative(['--dev', ...verboseFlags], work);
      assert.equal(bNormal.status, 0, bNormal.stderr);
      assert.doesNotMatch(
        bNormal.stderr,
        /\[phpurs\] mu frontend:/,
        'non-verbose build must not replay verbose diagnostics',
      );

      // 11c. External --ffi <dir> edit invalidation
      const ffiExtDir = join(work, 'extra-ffi');
      mkdirSync(ffiExtDir, { recursive: true });
      const extFfiFile = join(ffiExtDir, 'ExtFfi.php');
      writeSource(
        extFfiFile,
        '<?php\ndeclare(strict_types=1);\nfunction extBadge(string $s): string { return "A:" . $s; }\n',
        12,
      );
      const extModPath = join(work, 'src', 'ExtFfi.purs');
      writeSource(
        extModPath,
        'module ExtFfi (extBadge) where\nforeign import extBadge :: String -> String\n',
        12,
      );
      const mainBeforeExt = readFileSync(mainPath, 'utf8');
      writeSource(
        mainPath,
        mainBeforeExt
          .replace('import Util', 'import ExtFfi (extBadge)\nimport Util')
          .replace('renderPayload (PRec', 'extBadge (renderPayload (PRec')
          .replace('Wrap 42 }))', 'Wrap 42 })))'),
        12,
      );
      const bExt1 = runNative(['--dev', '--ffi', ffiExtDir, ...daemonFlags], work);
      assert.equal(bExt1.status, 0, bExt1.stderr);
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        'A:<ffi:v2:true:42>\n<ffi:-0.0E>|true|false\n',
      );
      writeSource(
        extFfiFile,
        '<?php\ndeclare(strict_types=1);\nfunction extBadge(string $s): string { return "B:" . $s; }\n',
        14,
      );
      const bExt2 = runNative(['--dev', '--ffi', ffiExtDir, ...daemonFlags], work);
      assert.equal(bExt2.status, 0, bExt2.stderr);
      assert.equal(
        runPhpOk(work, join(dOut, 'Main', 'main.mod.php')),
        'B:<ffi:v2:true:42>\n<ffi:-0.0E>|true|false\n',
      );
      unlinkSync(extModPath);
      writeSource(mainPath, mainBeforeExt, 16);
      const bRestore = runNative(['--dev', ...daemonFlags], work);
      assert.equal(bRestore.status, 0, bRestore.stderr);
      assertOutputParity(dOut, cOut, 'restore after --ffi test');

      // 11d. composer.json change invalidation (missing vendor/autoload.php warning appears)
      const composerPath = join(work, 'composer.json');
      writeSource(composerPath, JSON.stringify({ require: { 'acme/example': '^1.0' } }) + '\n', 18);
      const bComp = runNative(
        ['--daemon', '--socket', sock, '--dev', '--main', 'Main', '--output', dOut],
        work,
      );
      assert.equal(bComp.status, 0, bComp.stderr);
      assert.match(bComp.stderr, /composer install|MissingComposerAutoload/);
      unlinkSync(composerPath);
      const bCompGone = runNative(
        ['--daemon', '--socket', sock, '--dev', '--main', 'Main', '--output', dOut],
        work,
      );
      assert.equal(bCompGone.status, 0, bCompGone.stderr);
      assert.doesNotMatch(bCompGone.stderr, /MissingComposerAutoload/);

      // 11e. Non-TTY stderr must never emit the interactive daemon tip
      const nonTty = runNative(['--dev', '--main', 'Main', '--output', cOut], work, {
        PHPURS_DAEMON: '',
        CI: '',
      });
      assert.equal(nonTty.status, 0, nonTty.stderr);
      assert.doesNotMatch(nonTty.stderr, /tip: pass --daemon/);

      // 12. Stop explicit daemon
      const stop1 = runNative(['daemon', 'stop', '--socket', sock], work);
      assert.equal(stop1.status, 0, stop1.stderr);
      assert.ok(!existsSync(sock), 'socket must be unlinked after stop');

      // 13. Auto-start on --daemon without prior daemon start
      const autoOut = join(work, 'out-auto');
      const bAuto = runNative(
        ['--daemon', '--socket', autoSock, '--dev', '--main', 'Main', '--output', autoOut, '-q'],
        work,
      );
      assert.equal(bAuto.status, 0, bAuto.stderr);
      assertOutputParity(autoOut, cOut, 'auto-started daemon build');
      const stAuto = runNative(['daemon', 'status', '--socket', autoSock], work);
      assert.equal(stAuto.status, 0, stAuto.stderr);
      const stopAuto = runNative(['daemon', 'stop', '--socket', autoSock], work);
      assert.equal(stopAuto.status, 0, stopAuto.stderr);
      assert.ok(!existsSync(autoSock), 'auto-started socket must be unlinked after stop');

      // 14. PHPURS_DAEMON=1 opt-in env var (and --no-daemon / CI=true overrides)
      const envSock = join(work, 'env.sock');
      try {
        const envOut = join(work, 'out-env');
        const bEnv = runNative(
          ['--socket', envSock, '--dev', '--main', 'Main', '--output', envOut, '-q'],
          work,
          { PHPURS_DAEMON: '1', CI: '' },
        );
        assert.equal(bEnv.status, 0, bEnv.stderr);
        assertOutputParity(envOut, cOut, 'PHPURS_DAEMON=1 auto-start');
        const stEnv = runNative(['daemon', 'status', '--socket', envSock], work);
        assert.equal(stEnv.status, 0, stEnv.stderr);
        const stopEnv = runNative(['daemon', 'stop', '--socket', envSock], work);
        assert.equal(stopEnv.status, 0, stopEnv.stderr);

        // --no-daemon must NOT start a daemon even with PHPURS_DAEMON=1
        const noDaemonOut = join(work, 'out-nodaemon');
        const bNoDaemon = runNative(
          [
            '--no-daemon',
            '--socket',
            envSock,
            '--dev',
            '--main',
            'Main',
            '--output',
            noDaemonOut,
            '-q',
          ],
          work,
          { PHPURS_DAEMON: '1', CI: '' },
        );
        assert.equal(bNoDaemon.status, 0, bNoDaemon.stderr);
        assert.ok(!existsSync(envSock), '--no-daemon must not start daemon');

        // CI=true must suppress PHPURS_DAEMON=1 auto-activation
        const ciOut = join(work, 'out-ci');
        const bCi = runNative(
          ['--socket', envSock, '--dev', '--main', 'Main', '--output', ciOut, '-q'],
          work,
          { PHPURS_DAEMON: '1', CI: 'true' },
        );
        assert.equal(bCi.status, 0, bCi.stderr);
        assert.ok(!existsSync(envSock), 'CI=true must not auto-start daemon via PHPURS_DAEMON=1');
      } finally {
        runNative(['daemon', 'stop', '--socket', envSock], work);
      }

      // 15. LRU workspace cap (max 4 workspaces in memory)
      const lruSock = join(work, 'lru.sock');
      try {
        const sLru = runNative(['daemon', 'start', '--socket', lruSock], work);
        assert.equal(sLru.status, 0, sLru.stderr);
        for (let i = 1; i <= 5; i++) {
          const outDir = join(work, `out-lru-${i}`);
          const r = runNative(
            ['--daemon', '--socket', lruSock, '--dev', '--main', 'Main', '--output', outDir, '-q'],
            work,
          );
          assert.equal(r.status, 0, r.stderr);
        }
        const stLru = runNative(['daemon', 'status', '--socket', lruSock], work);
        assert.equal(stLru.status, 0, stLru.stderr);
        const wsMatch = stLru.stdout.match(/workspaces=(\d+)/);
        assert.ok(wsMatch, `expected workspaces=N in status: ${stLru.stdout}`);
        assert.ok(Number(wsMatch[1]) <= 4, `expected LRU cap <= 4 workspaces, got ${wsMatch[1]}`);
      } finally {
        runNative(['daemon', 'stop', '--socket', lruSock], work);
      }

      // 16. Auto-shutdown after inactivity (PHPURS_DAEMON_IDLE_SECS=1)
      const idleSock = join(work, 'idle.sock');
      try {
        const sIdle = runNative(['daemon', 'start', '--socket', idleSock], work, {
          PHPURS_DAEMON_IDLE_SECS: '1',
        });
        assert.equal(sIdle.status, 0, sIdle.stderr);
        const stRunning = runNative(['daemon', 'status', '--socket', idleSock], work);
        assert.equal(stRunning.status, 0, stRunning.stderr);
        const deadline = Date.now() + 5_000;
        while (existsSync(idleSock) && Date.now() < deadline) {
          Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 100);
        }
        assert.ok(
          !existsSync(idleSock),
          'idle daemon must auto-exit and unlink socket after PHPURS_DAEMON_IDLE_SECS',
        );
        const stGone = runNative(['daemon', 'status', '--socket', idleSock], work);
        assert.notEqual(stGone.status, 0, 'status after idle auto-shutdown must exit non-zero');
      } finally {
        runNative(['daemon', 'stop', '--socket', idleSock], work);
      }
    } finally {
      runNative(['daemon', 'stop', '--socket', sock], work);
      runNative(['daemon', 'stop', '--socket', autoSock], work);
      rmSync(work, { recursive: true, force: true });
    }
  },
);

test(
  'daemon: invalidates nested new dirs, newly imported pruned modules, and wiped output',
  { skip: !existsSync(NATIVE_BIN) || process.platform === 'win32' },
  () => {
    const work = mkdtempSync(join(tmpdir(), 'phpurs-daemon-inval-'));
    const sock = join(work, 'inval.sock');
    try {
      mkdirSync(join(work, 'src', 'App'), { recursive: true });
      writeSource(
        join(work, 'spago.yaml'),
        ['package:', '  name: daemon-inval-fixture', '  dependencies: []', ''].join('\n'),
      );
      writeSource(
        join(work, 'src', 'App', 'Io.php'),
        [
          '<?php',
          'declare(strict_types=1);',
          'function printLine(string $s): void { echo $s . PHP_EOL; }',
          'function concatStr(string $a, string $b): string { return $a . $b; }',
          '',
        ].join('\n'),
      );
      writeSource(
        join(work, 'src', 'App', 'Io.purs'),
        [
          'module App.Io (Effect, Unit(..), printLine, concatStr) where',
          'foreign import data Effect :: Type -> Type',
          'data Unit = Unit',
          'foreign import printLine :: String -> Effect Unit',
          'foreign import concatStr :: String -> String -> String',
          '',
        ].join('\n'),
      );
      writeSource(
        join(work, 'src', 'App', 'Dormant.purs'),
        ['module App.Dormant (label) where', 'label :: String', 'label = "dormant-v1"', ''].join(
          '\n',
        ),
      );
      writeSource(
        join(work, 'src', 'App', 'Main.purs'),
        [
          'module App.Main (main) where',
          'import App.Io (Effect, Unit, printLine)',
          'main :: Effect Unit',
          'main = printLine "base"',
          '',
        ].join('\n'),
      );

      const dOut = join(work, 'out-daemon');
      const cOut = join(work, 'out-cold');
      const baseFlags = [
        '--daemon',
        '--socket',
        sock,
        '--dev',
        '--main',
        'App.Main',
        '--output',
        dOut,
        '-q',
      ];
      const coldFlags = ['--no-cache', '--dev', '--main', 'App.Main', '--output', cOut, '-q'];

      const b0 = runNative(baseFlags, work);
      assert.equal(b0.status, 0, b0.stderr);
      assert.equal(runPhpOk(work, join(dOut, 'App.Main', 'main.mod.php')), 'base\n');

      // 1. Import an already-existing pruned dormant module, then edit it.
      writeSource(
        join(work, 'src', 'App', 'Main.purs'),
        [
          'module App.Main (main) where',
          'import App.Io (Effect, Unit, printLine)',
          'import App.Dormant (label)',
          'main :: Effect Unit',
          'main = printLine label',
          '',
        ].join('\n'),
        2,
      );
      const b1 = runNative(baseFlags, work);
      assert.equal(b1.status, 0, b1.stderr);
      assert.equal(runPhpOk(work, join(dOut, 'App.Main', 'main.mod.php')), 'dormant-v1\n');

      writeSource(
        join(work, 'src', 'App', 'Dormant.purs'),
        ['module App.Dormant (label) where', 'label :: String', 'label = "dormant-v2"', ''].join(
          '\n',
        ),
        4,
      );
      const b2 = runNative(baseFlags, work);
      assert.equal(b2.status, 0, b2.stderr);
      assert.equal(runPhpOk(work, join(dOut, 'App.Main', 'main.mod.php')), 'dormant-v2\n');

      // 2. Create a brand-new sibling nested directory under src/ (no direct .purs in src/).
      mkdirSync(join(work, 'src', 'Feature', 'Deep'), { recursive: true });
      writeSource(
        join(work, 'src', 'Feature', 'Deep', 'Helper.purs'),
        ['module Feature.Deep.Helper (msg) where', 'msg :: String', 'msg = "nested-v1"', ''].join(
          '\n',
        ),
        6,
      );
      writeSource(
        join(work, 'src', 'App', 'Main.purs'),
        [
          'module App.Main (main) where',
          'import App.Io (Effect, Unit, concatStr, printLine)',
          'import App.Dormant (label)',
          'import Feature.Deep.Helper (msg)',
          'main :: Effect Unit',
          'main = printLine (concatStr label (concatStr ":" msg))',
          '',
        ].join('\n'),
        8,
      );
      const b3 = runNative(baseFlags, work);
      assert.equal(b3.status, 0, b3.stderr);
      assert.equal(
        runPhpOk(work, join(dOut, 'App.Main', 'main.mod.php')),
        'dormant-v2:nested-v1\n',
      );

      writeSource(
        join(work, 'src', 'Feature', 'Deep', 'Helper.purs'),
        ['module Feature.Deep.Helper (msg) where', 'msg :: String', 'msg = "nested-v2"', ''].join(
          '\n',
        ),
        10,
      );
      const b4 = runNative(baseFlags, work);
      assert.equal(b4.status, 0, b4.stderr);
      assert.equal(
        runPhpOk(work, join(dOut, 'App.Main', 'main.mod.php')),
        'dormant-v2:nested-v2\n',
      );

      // 3. Wipe output/ and --force rebuild while daemon stays warm.
      rmSync(dOut, { recursive: true, force: true });
      const bWiped = runNative(baseFlags, work);
      assert.equal(bWiped.status, 0, bWiped.stderr);
      rmSync(cOut, { recursive: true, force: true });
      const cWiped = runNative(coldFlags, work);
      assert.equal(cWiped.status, 0, cWiped.stderr);
      assertOutputParity(dOut, cOut, 'wiped output rebuild');

      const bForce = runNative(['--force', ...baseFlags], work);
      assert.equal(bForce.status, 0, bForce.stderr);
      assertOutputParity(dOut, cOut, 'forced warm daemon rebuild');
    } finally {
      runNative(['daemon', 'stop', '--socket', sock], work);
      rmSync(work, { recursive: true, force: true });
    }
  },
);
