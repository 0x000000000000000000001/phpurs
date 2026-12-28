// Option parsing is pure and precedes every build; invalid values must fail
// before any output is touched.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { isLeft, isRight } from '../../../output/Data.Either/index.js';
import { parseOptions, phpursVersion } from '../../../output/Main.Options/index.js';
import { resolveCliBin, runPhp, spawnCli, temporaryRoot } from '../fixtures/cli.mjs';

const root = fileURLToPath(new URL('../../..', import.meta.url));
const pkg = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));
const cliBin = resolveCliBin();

const parse = (args) => parseOptions(args);

function runCliOk(args, cwd) {
  const res = spawnCli(args, { cli: cliBin, cwd });
  assert.equal(res.status, 0, res.stdout + res.stderr);
  return res.stdout;
}

function runPhpOk(cwd, file) {
  const res = runPhp(cwd, file);
  assert.equal(res.status, 0, res.stdout + res.stderr);
  return res.stdout;
}

test('options: defaults', () => {
  const result = parse([]);
  assert.ok(isRight(result), result.value0);
  const options = result.value0;
  assert.equal(options.outputDir, 'output');
  assert.equal(options.verbose, false);
  assert.equal(options.quiet, false);
  assert.equal(options.devMode, false);
  assert.equal(options.watchMode, false);
  assert.equal(options.daemon, false);
  assert.equal(options.noDaemon, false);
  assert.equal(options.daemonSocket.constructor.name, 'Nothing');
  assert.equal(options.noCache, false);
  assert.equal(options.profilePurmeta, false);
  assert.deepEqual(options.emission, { emitModules: true, emitBundle: false });
});

test('options: bundle modes and explicit output', () => {
  const bundle = parse(['--bundle', '--main', 'App.Main', '--output', 'dist']).value0;
  assert.deepEqual(bundle.emission, { emitModules: true, emitBundle: true });
  assert.equal(bundle.outputDir, 'dist');

  const only = parse(['--bundle-only']).value0;
  assert.deepEqual(only.emission, { emitModules: false, emitBundle: true });
});

test('options: first output occurrence wins and switches are booleans', () => {
  const options = parse([
    '--output',
    'first',
    '--output',
    'second',
    '--verbose',
    '--no-cache',
    '--profile-purmeta',
  ]).value0;
  assert.equal(options.outputDir, 'first');
  assert.equal(options.verbose, true);
  assert.equal(options.noCache, true);
  assert.equal(options.profilePurmeta, true);
});

test('options: invalid budget, rewrite limit, and conflicting flags fail', () => {
  assert.ok(isLeft(parse(['--purmeta-cache-mib', 'not-a-number'])));
  assert.ok(isLeft(parse(['--rewrite-limit', '0'])));
  assert.ok(isLeft(parse(['--dev', '--release'])));
  assert.ok(isLeft(parse(['--verbose', '--quiet'])));
  assert.ok(isLeft(parse(['--verbose', '-q'])));
  assert.ok(isLeft(parse(['--watch', '--from-corefn'])));
  assert.ok(isLeft(parse(['--daemon', '--no-daemon'])));
  assert.ok(isLeft(parse(['--daemon', '--watch'])));
  assert.ok(isLeft(parse(['--socket'])));

  const daemonOpts = parse(['--dev', '--daemon', '--socket', '/tmp/custom.sock', '-q']).value0;
  assert.equal(daemonOpts.devMode, true);
  assert.equal(daemonOpts.daemon, true);
  assert.equal(daemonOpts.noDaemon, false);
  assert.equal(daemonOpts.daemonSocket.value0, '/tmp/custom.sock');

  const noDaemonOpts = parse(['--no-daemon', '--socket=/tmp/alt.sock']).value0;
  assert.equal(noDaemonOpts.daemon, false);
  assert.equal(noDaemonOpts.noDaemon, true);
  assert.equal(noDaemonOpts.daemonSocket.value0, '/tmp/alt.sock');

  const devWatch = parse(['--dev', '--watch', '-q']).value0;
  assert.equal(devWatch.devMode, true);
  assert.equal(devWatch.watchMode, true);
  assert.equal(devWatch.quiet, true);
});

test('cli: --version matches package.json and init scaffolds a runnable project', (t) => {
  assert.equal(phpursVersion, pkg.version);
  const out = runCliOk(['--version'], root).trim();
  assert.equal(out, `phpurs ${pkg.version}`);

  const dir = temporaryRoot(t, 'phpurs-init-cli-');
  const projectDir = path.join(dir, 'hello');
  runCliOk(['init', projectDir], dir);
  assert.ok(fs.existsSync(path.join(projectDir, 'spago.yaml')));
  assert.ok(fs.existsSync(path.join(projectDir, 'src/Main.purs')));
  assert.ok(fs.existsSync(path.join(projectDir, 'src/Main.php')));

  // Re-running without --force must fail cleanly.
  assert.notEqual(spawnCli(['init', projectDir], { cli: cliBin, cwd: dir }).status, 0);
  // Re-running with --force succeeds.
  runCliOk(['init', projectDir, '--force'], dir);

  // Compile and run both modular and bundle outputs.
  runCliOk(['--main', 'Main', '--bundle'], projectDir);
  const modOut = runPhpOk(projectDir, 'output/Main/main.mod.php');
  const bundleOut = runPhpOk(projectDir, 'output/Main/main.bundle.php');
  assert.equal(modOut, 'Hello from phpurs!\nfib(35) = 9227465\n');
  assert.equal(bundleOut, modOut);

  // --dev + -q must compile silently and produce identical runtime output.
  const quietDev = runCliOk(['--dev', '-q', '--main', 'Main', '--bundle'], projectDir);
  assert.equal(quietDev, '');
  assert.equal(runPhpOk(projectDir, 'output/Main/main.mod.php'), modOut);
  assert.equal(runPhpOk(projectDir, 'output/Main/main.bundle.php'), modOut);
});

test('cli: --watch rebuilds on source change and exits cleanly on SIGTERM', async (t) => {
  const dir = temporaryRoot(t, 'phpurs-watch-cli-');
  const projectDir = path.join(dir, 'app');
  runCliOk(['init', projectDir], dir);
  const isJs = /\.[cm]?js$/.test(cliBin);
  const child = spawn(
    isJs ? process.execPath : cliBin,
    [...(isJs ? [cliBin] : []), '--dev', '--watch', '--main', 'Main'],
    { cwd: projectDir, stdio: ['ignore', 'pipe', 'pipe'] },
  );
  let stderr = '';
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => {
    stderr += chunk;
  });
  const waitFor = (pattern, timeoutMs = 15000) =>
    new Promise((resolve, reject) => {
      const started = Date.now();
      const check = () => {
        if (pattern.test(stderr)) return resolve();
        if (Date.now() - started > timeoutMs) {
          return reject(new Error(`Timed out waiting for ${pattern}; stderr:\n${stderr}`));
        }
        setTimeout(check, 50);
      };
      check();
    });

  await waitFor(/--watch: watching \d+ file\(s\)/);
  const mainPurs = path.join(projectDir, 'src/Main.purs');
  const updated = fs
    .readFileSync(mainPurs, 'utf8')
    .replace('Hello from phpurs!', 'Hello from watch!');
  fs.writeFileSync(mainPurs, updated);

  await waitFor(/--watch: change detected, rebuilding/);
  await waitFor(/--watch: change detected, rebuilding[\s\S]*--watch: watching \d+ file\(s\)/);

  child.kill('SIGTERM');
  const code = await new Promise((resolve) => child.once('exit', (c) => resolve(c)));
  assert.equal(code, 0, `expected exit 0 on SIGTERM; stderr:\n${stderr}`);
  assert.match(stderr, /--watch: stopped cleanly/);

  assert.equal(
    runPhpOk(projectDir, 'output/Main/main.mod.php'),
    'Hello from watch!\nfib(35) = 9227465\n',
  );
});
