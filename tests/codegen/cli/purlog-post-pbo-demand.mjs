// Whole-program Post-PBO Purlog.Demand end-to-end tests:
// - Cross-module PBO-inlined binding pruning vs PHPURS_NO_POST_PBO_DEMAND=1 and --dev
// - Multi-type runtime parity (Int, Number NaN/-0.0/+0.0/+Inf/-Inf, Boolean, String, Record, ADT, newtype)
// - Promoted private binding exposed by cross-module PBO inlining
// - Incremental cache wake-up on the same --output cache dir + Step 3 mtime preservation
// - Both modular PHP and --bundle-only, plus JS == native byte-for-byte identity
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { runPhp, snapshotFiles, spawnCli, temporaryRoot } from '../fixtures/cli.mjs';

const ROOT = path.resolve(fileURLToPath(new URL('../../..', import.meta.url)));
const JS_BIN = path.join(ROOT, 'bin', 'phpurs.js');
const NATIVE_BIN = path.join(ROOT, 'bin', 'phpurs-native');

function writeFile(root, rel, contents) {
  const target = path.join(root, rel);
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, contents, 'utf8');
}

function makeMainSource(useWakeRec) {
  return [
    'module Main (main) where',
    '',
    'import Helpers (Box(..), Tag(..), exposedViaInline, inlinedScale, inlinedTag, multiTypeDigest, ops)',
    'import Peer (peerSum)',
    'import RuntimeFfi (Effect, Unit, concatStr, divNum, negNum, printLine, showInt)',
    '',
    'main :: Effect Unit',
    'main =',
    '  let',
    '    scaled = inlinedScale 7',
    '    tagged = inlinedTag "ok"',
    '    promoted = exposedViaInline 6',
    `    branched = ${useWakeRec ? 'ops.heavy 5' : 'ops.fast 5'}`,
    '    peerVal = peerSum 4 0',
    '    digest = multiTypeDigest',
    '      (Box scaled)',
    '      (TagRec { label: tagged, flag: true, val: divNum 1.0 2.0 })',
    '      (TagInt promoted)',
    '      (divNum 0.0 0.0)',
    '      (negNum 0.0)',
    '      0.0',
    '      (divNum 1.0 0.0)',
    '      (divNum (negNum 1.0) 0.0)',
    '  in',
    '    printLine (concatStr digest (concatStr "|b=" (concatStr (showInt branched) (concatStr "|p=" (showInt peerVal)))))',
    '',
  ].join('\n');
}

function createProject(root, useWakeRec = false) {
  writeFile(
    root,
    'spago.yaml',
    ['package:', '  name: post-pbo-demo', '  dependencies: []', 'workspace: {}', ''].join('\n'),
  );
  writeFile(
    root,
    'spago.lock',
    JSON.stringify({
      workspace: {
        packages: {
          'post-pbo-demo': {
            path: '.',
            core: { dependencies: [] },
            test: { dependencies: [] },
          },
        },
      },
      packages: {},
    }),
  );
  writeFile(
    root,
    'src/RuntimeFfi.php',
    [
      '<?php',
      'declare(strict_types=1);',
      '',
      'function addInt(int $a, int $b): int { return $a + $b; }',
      'function subInt(int $a, int $b): int { return $a - $b; }',
      'function mulInt(int $a, int $b): int { return $a * $b; }',
      'function leInt(int $a, int $b): bool { return $a <= $b; }',
      'function divNum(float $a, float $b): float { return fdiv($a, $b); }',
      'function negNum(float $x): float { return -$x; }',
      'function concatStr(string $a, string $b): string { return $a . $b; }',
      'function showInt(int $n): string { return (string)$n; }',
      'function showBool(bool $b): string { return $b ? "true" : "false"; }',
      'function showNum(float $x): string {',
      '    if (is_nan($x)) return "NaN";',
      '    if (is_infinite($x)) return $x > 0 ? "+Inf" : "-Inf";',
      '    if ($x == 0.0) return (fdiv(1.0, $x) < 0.0) ? "-0.0" : "+0.0";',
      '    return (string)$x;',
      '}',
      'function printLine(string $s): void { echo $s . "\\n"; }',
      '',
    ].join('\n'),
  );
  writeFile(
    root,
    'src/RuntimeFfi.purs',
    [
      'module RuntimeFfi where',
      '',
      'foreign import data Effect :: Type -> Type',
      'data Unit = Unit',
      '',
      'foreign import addInt :: Int -> Int -> Int',
      'foreign import subInt :: Int -> Int -> Int',
      'foreign import mulInt :: Int -> Int -> Int',
      'foreign import leInt :: Int -> Int -> Boolean',
      'foreign import divNum :: Number -> Number -> Number',
      'foreign import negNum :: Number -> Number',
      'foreign import concatStr :: String -> String -> String',
      'foreign import showInt :: Int -> String',
      'foreign import showBool :: Boolean -> String',
      'foreign import showNum :: Number -> String',
      'foreign import printLine :: String -> Effect Unit',
      '',
    ].join('\n'),
  );
  writeFile(
    root,
    'src/Peer.purs',
    [
      'module Peer (peerSum) where',
      '',
      'import RuntimeFfi (addInt, leInt, subInt)',
      '',
      'peerSum :: Int -> Int -> Int',
      'peerSum n acc = if leInt n 0 then acc else peerSum (subInt n 1) (addInt acc n)',
      '',
    ].join('\n'),
  );
  writeFile(
    root,
    'src/Helpers.purs',
    [
      'module Helpers',
      '  ( Box(..)',
      '  , Tag(..)',
      '  , inlinedScale',
      '  , inlinedTag',
      '  , exposedViaInline',
      '  , ops',
      '  , multiTypeDigest',
      '  ) where',
      '',
      'import RuntimeFfi (addInt, concatStr, leInt, mulInt, showBool, showInt, showNum, subInt)',
      '',
      'newtype Box a = Box a',
      '',
      'data Tag',
      '  = TagInt Int',
      '  | TagRec { label :: String, flag :: Boolean, val :: Number }',
      '',
      'inlinedScale :: Int -> Int',
      'inlinedScale x = addInt (mulInt x 2) 3',
      '',
      'inlinedTag :: String -> String',
      'inlinedTag s = concatStr "[" (concatStr s "]")',
      '',
      'privateRecAcc :: Int -> Int -> Int',
      'privateRecAcc n acc = if leInt n 0 then acc else privateRecAcc (subInt n 1) (addInt acc n)',
      '',
      'exposedViaInline :: Int -> Int',
      'exposedViaInline n = privateRecAcc n 0',
      '',
      'wakeableRec :: Int -> Int -> Int',
      'wakeableRec n acc =',
      '  if leInt n 0 then acc else wakeableRec (subInt n 1) (addInt acc (mulInt n 2))',
      '',
      'ops :: { fast :: Int -> Int, heavy :: Int -> Int }',
      'ops = { fast: inlinedScale, heavy: \\n -> wakeableRec n 0 }',
      '',
      'renderTag :: Tag -> String',
      'renderTag tag = case tag of',
      '  TagInt k -> concatStr "I:" (showInt k)',
      '  TagRec r -> concatStr "R:" (concatStr r.label (concatStr ":" (concatStr (showBool r.flag) (concatStr ":" (showNum r.val)))))',
      '',
      'multiTypeDigest',
      '  :: Box Int -> Tag -> Tag -> Number -> Number -> Number -> Number -> Number -> String',
      'multiTypeDigest (Box n) t1 t2 nanVal negZero posZero posInf negInf =',
      '  concatStr (showInt n)',
      '    ( concatStr "|"',
      '        ( concatStr (renderTag t1)',
      '            ( concatStr "|"',
      '                ( concatStr (renderTag t2)',
      '                    ( concatStr "|"',
      '                        ( concatStr (showNum nanVal)',
      '                            ( concatStr ","',
      '                                ( concatStr (showNum negZero)',
      '                                    ( concatStr ","',
      '                                        ( concatStr (showNum posZero)',
      '                                            ( concatStr ","',
      '                                                ( concatStr (showNum posInf)',
      '                                                    (concatStr "," (showNum negInf))',
      '                                                )',
      '                                            )',
      '                                        )',
      '                                    )',
      '                                )',
      '                            )',
      '                        )',
      '                    )',
      '                )',
      '            )',
      '        )',
      '    )',
      '',
    ].join('\n'),
  );
  writeFile(root, 'src/Main.purs', makeMainSource(useWakeRec));
}

function runCompiler(cli, root, args, envExtra = {}) {
  const env = { ...process.env, ...envExtra };
  if (envExtra.PHPURS_NO_PURLOG === undefined) delete env.PHPURS_NO_PURLOG;
  if (envExtra.PHPURS_NO_POST_PBO_DEMAND === undefined) delete env.PHPURS_NO_POST_PBO_DEMAND;
  const res = spawnCli(['--spago', '--main', 'Main', '--verbose', ...args], {
    cli,
    cwd: root,
    env,
    timeout: 60000,
  });
  assert.equal(res.status, 0, (res.error || '') + res.stdout + res.stderr);
  const stats = res.stderr.match(/cache: (\d+) hits, (\d+) misses, (\d+) stores/);
  return {
    stdout: res.stdout,
    stderr: res.stderr,
    counts: stats ? stats.slice(1).map(Number) : null,
    generated: [...res.stdout.matchAll(/Generating PHP code for (\S+)/g)].map((m) => m[1]),
  };
}

function runPhpExpect(root, relFile, expectedStdout) {
  const php = runPhp(root, path.join(root, relFile));
  assert.equal(php.status, 0, php.stdout + php.stderr);
  assert.equal(php.stderr, '');
  assert.equal(php.stdout, expectedStdout);
}

const EXPECTED_STEP1 = '17|R:[ok]:true:0.5|I:21|NaN,-0.0,+0.0,+Inf,-Inf|b=13|p=10\n';
const EXPECTED_STEP2 = '17|R:[ok]:true:0.5|I:21|NaN,-0.0,+0.0,+Inf,-Inf|b=30|p=10\n';

function isolatedWorkspace(t, prefix) {
  const outer = temporaryRoot(t, prefix);
  const ws = path.join(outer, 'workspace');
  fs.mkdirSync(ws, { recursive: true });
  return ws;
}

function runHostSuite(t, label, cli) {
  for (const mode of ['modular', 'bundle-only']) {
    const modeArgs = mode === 'bundle-only' ? ['--bundle-only'] : [];
    const entryFile = mode === 'bundle-only' ? 'Main/main.bundle.php' : 'Main/main.mod.php';
    const helpersFile = mode === 'bundle-only' ? 'Main/main.bundle.php' : 'Helpers/index.php';

    // 1. Pruning vs PHPURS_NO_POST_PBO_DEMAND=1, multi-type parity, promoted private binding, and --dev.
    const root = isolatedWorkspace(t, `phpurs-postpbo-${label}-${mode}-`);
    createProject(root, false);

    const onRes = runCompiler(cli, root, [...modeArgs, '--output', 'out-on']);
    assert.match(onRes.stderr, /purlog post-pbo demand:/);
    runPhpExpect(root, `out-on/${entryFile}`, EXPECTED_STEP1);
    const onCode = fs.readFileSync(path.join(root, 'out-on', helpersFile), 'utf8');
    assert.doesNotMatch(onCode, /Helpers_inlinedScale/, `${label}/${mode}: inlinedScale pruned`);
    assert.doesNotMatch(onCode, /Helpers_inlinedTag/, `${label}/${mode}: inlinedTag pruned`);
    assert.doesNotMatch(
      onCode,
      /Helpers_exposedViaInline/,
      `${label}/${mode}: exposedViaInline pruned`,
    );
    assert.doesNotMatch(onCode, /Helpers_wakeableRec/, `${label}/${mode}: wakeableRec pruned`);
    assert.doesNotMatch(onCode, /Helpers_ops\b/, `${label}/${mode}: ops dictionary pruned`);
    assert.match(onCode, /Helpers_privateRecAcc/, `${label}/${mode}: privateRecAcc promoted`);

    const offRes = runCompiler(cli, root, [...modeArgs, '--output', 'out-off'], {
      PHPURS_NO_POST_PBO_DEMAND: '1',
    });
    assert.doesNotMatch(offRes.stderr, /purlog post-pbo demand:/);
    runPhpExpect(root, `out-off/${entryFile}`, EXPECTED_STEP1);
    const offCode = fs.readFileSync(path.join(root, 'out-off', helpersFile), 'utf8');
    assert.match(offCode, /Helpers_inlinedScale/, `${label}/${mode}: kept when post-pbo disabled`);
    assert.match(offCode, /Helpers_inlinedTag/, `${label}/${mode}: kept when post-pbo disabled`);
    assert.match(offCode, /Helpers_wakeableRec/, `${label}/${mode}: kept when post-pbo disabled`);

    const devRes = runCompiler(cli, root, [...modeArgs, '--dev', '--output', 'out-dev']);
    assert.doesNotMatch(devRes.stderr, /purlog post-pbo demand:/);
    runPhpExpect(root, `out-dev/${entryFile}`, EXPECTED_STEP1);
    const devCode = fs.readFileSync(path.join(root, 'out-dev', helpersFile), 'utf8');
    assert.match(devCode, /Helpers_inlinedScale/, `${label}/${mode}: never pruned in --dev`);

    // 2. Incremental cache wake-up on the SAME --output cache dir:
    //    Step 1 prunes wakeableRec -> Step 2 edits Main.purs ONLY -> Helpers wakes up -> Step 3 preserves mtime!
    const incRoot = isolatedWorkspace(t, `phpurs-postpbo-inc-${label}-${mode}-`);
    createProject(incRoot, false);

    // Step 1: cold cached build prunes wakeableRec.
    const s1 = runCompiler(cli, incRoot, modeArgs);
    assert.deepEqual(s1.counts, [0, 4, 4]);
    runPhpExpect(incRoot, `output/${entryFile}`, EXPECTED_STEP1);
    assert.doesNotMatch(
      fs.readFileSync(path.join(incRoot, 'output', helpersFile), 'utf8'),
      /Helpers_wakeableRec/,
    );

    // Step 2: edit Main.purs ONLY so chooseBranch true 5 calls wakeableRec; Helpers must wake up while Peer stays cached!
    writeFile(incRoot, 'src/Main.purs', makeMainSource(true));
    const s2 = runCompiler(cli, incRoot, modeArgs);
    assert.ok(s2.generated.includes('Helpers'), `${label}/${mode}: Helpers must wake up`);
    assert.ok(s2.generated.includes('Main'), `${label}/${mode}: Main must rebuild`);
    assert.ok(!s2.generated.includes('Peer'), `${label}/${mode}: untouched Peer stays cached`);
    assert.match(
      fs.readFileSync(path.join(incRoot, 'output', helpersFile), 'utf8'),
      /Helpers_wakeableRec/,
    );
    runPhpExpect(incRoot, `output/${entryFile}`, EXPECTED_STEP2);

    // Verify Step 2 matches --no-cache byte-for-byte.
    runCompiler(cli, incRoot, [...modeArgs, '--no-cache', '--output', 'output-ref']);
    const refFile = fs.readFileSync(path.join(incRoot, 'output-ref', entryFile), 'utf8');
    const incFile = fs.readFileSync(path.join(incRoot, 'output', entryFile), 'utf8');
    assert.equal(incFile, refFile, `${label}/${mode}: woken output must match --no-cache`);
    if (mode === 'modular') {
      assert.equal(
        fs.readFileSync(path.join(incRoot, 'output/Helpers/index.php'), 'utf8'),
        fs.readFileSync(path.join(incRoot, 'output-ref/Helpers/index.php'), 'utf8'),
        `${label}/${mode}: woken Helpers/index.php must match --no-cache`,
      );
    }

    // Step 3: no-op rebuild preserves mtimes and hits all 4 cached modules!
    const oldTime = new Date('2001-01-01T00:00:00Z');
    const phpPaths = Object.keys(snapshotFiles(incRoot, 'output', /\.php$/));
    assert.ok(phpPaths.length > 0);
    for (const rel of phpPaths) {
      fs.utimesSync(path.join(incRoot, 'output', rel), oldTime, oldTime);
    }
    const s3 = runCompiler(cli, incRoot, modeArgs);
    assert.deepEqual(s3.counts, [4, 0, 0]);
    assert.deepEqual(s3.generated, []);
    for (const rel of phpPaths) {
      assert.equal(
        fs.statSync(path.join(incRoot, 'output', rel)).mtimeMs,
        oldTime.getTime(),
        `${label}/${mode}: no-op rebuild must preserve mtime of ${rel}`,
      );
    }
    runPhpExpect(incRoot, `output/${entryFile}`, EXPECTED_STEP2);

    // Step 4: toggling PHPURS_NO_POST_PBO_DEMAND=1 on the same output dir stays cache-disjoint!
    const toggleOff = runCompiler(cli, incRoot, modeArgs, { PHPURS_NO_POST_PBO_DEMAND: '1' });
    assert.deepEqual(toggleOff.counts, [0, 4, 4]);
    assert.match(
      fs.readFileSync(path.join(incRoot, 'output', helpersFile), 'utf8'),
      /Helpers_inlinedScale/,
    );
    const toggleBack = runCompiler(cli, incRoot, modeArgs);
    assert.deepEqual(toggleBack.counts, [4, 0, 0]);
    assert.doesNotMatch(
      fs.readFileSync(path.join(incRoot, 'output', helpersFile), 'utf8'),
      /Helpers_inlinedScale/,
    );
    runPhpExpect(incRoot, `output/${entryFile}`, EXPECTED_STEP2);
  }
}

test('Post-PBO Purlog.Demand (JS host): pruning, multi-type parity, promoted private, wake-up, modular & bundle-only', (t) => {
  runHostSuite(t, 'js', JS_BIN);
});

test(
  'Post-PBO Purlog.Demand (native host): pruning, multi-type parity, promoted private, wake-up, modular & bundle-only',
  { skip: !fs.existsSync(NATIVE_BIN) },
  (t) => {
    runHostSuite(t, 'native', NATIVE_BIN);
  },
);

test(
  'Post-PBO Purlog.Demand: byte-for-byte output identity between JS and native hosts (modular & bundle-only)',
  { skip: !fs.existsSync(NATIVE_BIN) },
  (t) => {
    for (const modeArgs of [[], ['--bundle-only']]) {
      for (const useWakeRec of [false, true]) {
        const root = isolatedWorkspace(t, 'phpurs-postpbo-id-');
        createProject(root, useWakeRec);
        runCompiler(JS_BIN, root, [...modeArgs, '--no-cache', '--output', 'out-js']);
        runCompiler(NATIVE_BIN, root, [...modeArgs, '--no-cache', '--output', 'out-native']);
        const jsSnap = snapshotFiles(root, 'out-js', /\.php$/);
        const natSnap = snapshotFiles(root, 'out-native', /\.php$/);
        assert.deepEqual(Object.keys(natSnap), Object.keys(jsSnap));
        for (const rel of Object.keys(jsSnap)) {
          assert.ok(
            natSnap[rel].equals(jsSnap[rel]),
            `JS vs native mismatch in ${rel} (mode=${modeArgs.join(',') || 'modular'}, wake=${useWakeRec})`,
          );
        }
      }
    }
  },
);
