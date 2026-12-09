// Option parsing is pure and precedes every build; invalid values must fail
// before any output is touched.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { isLeft, isRight } from '../../../output/Data.Either/index.js';
import { parseOptions, phpursVersion } from '../../../output/Main.Options/index.js';

const root = fileURLToPath(new URL('../../..', import.meta.url));
const pkg = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));
const cliBin = path.join(root, 'bin/phpurs');

const parse = (args) => parseOptions(args);

test('options: defaults', () => {
  const result = parse([]);
  assert.ok(isRight(result), result.value0);
  const options = result.value0;
  assert.equal(options.outputDir, 'output');
  assert.equal(options.verbose, false);
  assert.equal(options.quiet, false);
  assert.equal(options.devMode, false);
  assert.equal(options.watchMode, false);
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

  const devWatch = parse(['--dev', '--watch', '-q']).value0;
  assert.equal(devWatch.devMode, true);
  assert.equal(devWatch.watchMode, true);
  assert.equal(devWatch.quiet, true);
});

test('cli: --version matches package.json and init scaffolds a runnable project', () => {
  assert.equal(phpursVersion, pkg.version);
  const env = { ...process.env, PHPURS_JS: '1' };
  const out = execFileSync(cliBin, ['--version'], { env, encoding: 'utf8' }).trim();
  assert.equal(out, `phpurs ${pkg.version}`);

  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-init-cli-'));
  try {
    const projectDir = path.join(dir, 'hello');
    execFileSync(cliBin, ['init', projectDir], { env, encoding: 'utf8' });
    assert.ok(fs.existsSync(path.join(projectDir, 'spago.yaml')));
    assert.ok(fs.existsSync(path.join(projectDir, 'src/Main.purs')));
    assert.ok(fs.existsSync(path.join(projectDir, 'src/Main.php')));

    // Re-running without --force must fail cleanly.
    assert.throws(() => execFileSync(cliBin, ['init', projectDir], { env, stdio: 'pipe' }));
    // Re-running with --force succeeds.
    execFileSync(cliBin, ['init', projectDir, '--force'], { env, encoding: 'utf8' });

    // Compile and run both modular and bundle outputs.
    execFileSync(cliBin, ['--main', 'Main', '--bundle'], {
      cwd: projectDir,
      env,
      encoding: 'utf8',
    });
    const modOut = execFileSync('php', ['-d', 'opcache.enable_cli=0', 'output/Main/main.mod.php'], {
      cwd: projectDir,
      encoding: 'utf8',
    });
    const bundleOut = execFileSync(
      'php',
      ['-d', 'opcache.enable_cli=0', 'output/Main/main.bundle.php'],
      { cwd: projectDir, encoding: 'utf8' },
    );
    assert.equal(modOut, 'Hello from phpurs!\nfib(35) = 9227465\n');
    assert.equal(bundleOut, modOut);

    // --dev + -q must compile silently and produce identical runtime output.
    const quietDev = execFileSync(cliBin, ['--dev', '-q', '--main', 'Main', '--bundle'], {
      cwd: projectDir,
      env,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    assert.equal(quietDev, '');
    const devModOut = execFileSync(
      'php',
      ['-d', 'opcache.enable_cli=0', 'output/Main/main.mod.php'],
      { cwd: projectDir, encoding: 'utf8' },
    );
    const devBundleOut = execFileSync(
      'php',
      ['-d', 'opcache.enable_cli=0', 'output/Main/main.bundle.php'],
      { cwd: projectDir, encoding: 'utf8' },
    );
    assert.equal(devModOut, modOut);
    assert.equal(devBundleOut, modOut);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('cli: --watch rebuilds on source change and exits cleanly on SIGTERM', async () => {
  const env = { ...process.env, PHPURS_JS: '1' };
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-watch-cli-'));
  try {
    const projectDir = path.join(dir, 'app');
    execFileSync(cliBin, ['init', projectDir], { env, encoding: 'utf8' });
    const child = spawn(cliBin, ['--dev', '--watch', '--main', 'Main'], {
      cwd: projectDir,
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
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

    const out = execFileSync('php', ['-d', 'opcache.enable_cli=0', 'output/Main/main.mod.php'], {
      cwd: projectDir,
      encoding: 'utf8',
    });
    assert.equal(out, 'Hello from watch!\nfib(35) = 9227465\n');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
