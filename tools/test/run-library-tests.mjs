#!/usr/bin/env node
// Run sibling `phpurs-*` PureScript library test suites autonomously using
// phpurs's embedded `mu` frontend (zero `purs` fork required).
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = fileURLToPath(new URL('../..', import.meta.url));

const DEFAULT_SUITES = [
  'console',
  'enums',
  'partial',
  'record',
  'refs',
  'st',
  'strings-extra',
  'unfoldable',
  'unsafe-coerce',
  'nullable',
  'simple-json',
];

const parseArgs = (argv) => {
  const defaultNative = path.join(rootDir, 'bin/phpurs-native');
  const defaultJs = path.join(rootDir, 'bin/phpurs.js');
  const opts = {
    bin: fs.existsSync(defaultNative) ? defaultNative : defaultJs,
    libRoot: path.resolve(rootDir, '..'),
    suites: [],
    jit: false,
    dev: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--bin') opts.bin = path.resolve(argv[++i]);
    else if (a === '--lib-root') opts.libRoot = path.resolve(argv[++i]);
    else if (a === '--jit') opts.jit = true;
    else if (a === '--dev') opts.dev = true;
    else if (a === '-h' || a === '--help') {
      console.log(
        'Usage: node tools/test/run-library-tests.mjs [--bin <phpurs>] [--lib-root <dir>] [--jit] [--dev] [pkg ...]',
      );
      process.exit(0);
    } else if (a.startsWith('-')) {
      throw new Error(`Unknown option: ${a}`);
    } else {
      opts.suites.push(a);
    }
  }
  if (opts.suites.length === 0) opts.suites = DEFAULT_SUITES;
  return opts;
};

const runSuite = (pkg, opts) => {
  const pkgDir = path.join(opts.libRoot, `phpurs-${pkg}`);
  if (!fs.existsSync(pkgDir)) {
    return { pkg, ok: false, stage: 'missing', detail: `Missing checkout ${pkgDir}` };
  }
  const hasPhpYaml = fs.existsSync(path.join(pkgDir, 'spago.php.yaml'));
  const hasMain = fs.existsSync(path.join(pkgDir, 'test/Main.purs'));
  if (!hasMain) {
    return { pkg, ok: false, stage: 'missing-test', detail: `No test/Main.purs in ${pkgDir}` };
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), `phpurs-libtest-${pkg}-`));
  const t0 = performance.now();
  try {
    // Copy package metadata into an isolated workspace pointing local extraPackages to libRoot.
    const yamlSrc = path.join(pkgDir, hasPhpYaml ? 'spago.php.yaml' : 'spago.yaml');
    let yamlText = fs.readFileSync(yamlSrc, 'utf8');
    yamlText = yamlText.replace(/\.\.\/phpurs-/g, `${opts.libRoot}/phpurs-`);
    fs.writeFileSync(path.join(tmp, 'spago.yaml'), yamlText);
    const lockSrc = path.join(pkgDir, 'spago.lock');
    if (fs.existsSync(lockSrc)) {
      let lockText = fs.readFileSync(lockSrc, 'utf8');
      lockText = lockText.replace(/\.\.\/phpurs-/g, `${opts.libRoot}/phpurs-`);
      fs.writeFileSync(path.join(tmp, 'spago.lock'), lockText);
    }
    fs.symlinkSync(path.join(pkgDir, 'src'), path.join(tmp, 'src'));
    fs.symlinkSync(path.join(pkgDir, 'test'), path.join(tmp, 'test'));
    const spagoCache = path.join(pkgDir, '.spago');
    if (fs.existsSync(spagoCache)) {
      fs.symlinkSync(spagoCache, path.join(tmp, '.spago'));
    } else {
      const spagoBin = fs.existsSync(path.join(rootDir, 'node_modules/.bin/spago'))
        ? path.join(rootDir, 'node_modules/.bin/spago')
        : 'spago';
      const shimDir = path.join(tmp, '.purs-version-shim');
      fs.mkdirSync(shimDir, { recursive: true });
      fs.writeFileSync(path.join(shimDir, 'purs'), '#!/bin/sh\necho 0.15.16\n', { mode: 0o755 });
      const fetched = spawnSync(spagoBin, ['fetch'], {
        cwd: tmp,
        encoding: 'utf8',
        timeout: 120000,
        env: { ...process.env, PATH: `${shimDir}${path.delimiter}${process.env.PATH || ''}` },
      });
      fs.rmSync(shimDir, { recursive: true, force: true });
      if (fetched.status !== 0) {
        return {
          pkg,
          ok: false,
          stage: 'spago-fetch',
          ms: performance.now() - t0,
          detail: (fetched.stderr || fetched.stdout || String(fetched.error)).trim(),
        };
      }
    }

    const args = ['--spago-test', '--main', 'Test.Main', '--output', 'output', '--bundle', '-q'];
    if (opts.dev) args.push('--dev');
    const comp = spawnSync(opts.bin, args, { cwd: tmp, encoding: 'utf8', timeout: 60000 });
    if (comp.status !== 0) {
      return {
        pkg,
        ok: false,
        stage: 'compile',
        ms: performance.now() - t0,
        detail: (comp.stderr || comp.stdout || String(comp.error)).trim(),
      };
    }

    const phpFlags = opts.jit
      ? ['-d', 'memory_limit=512M', '-d', 'opcache.enable_cli=1', '-d', 'opcache.jit=tracing']
      : ['-d', 'memory_limit=512M', '-d', 'opcache.enable_cli=0'];
    for (const entry of ['output/Test.Main/main.mod.php', 'output/Test.Main/main.bundle.php']) {
      const run = spawnSync('php', [...phpFlags, entry], {
        cwd: tmp,
        encoding: 'utf8',
        timeout: 30000,
      });
      if (run.status !== 0) {
        return {
          pkg,
          ok: false,
          stage: `php(${path.basename(entry)})`,
          ms: performance.now() - t0,
          detail: (run.stderr || run.stdout).trim(),
        };
      }
    }
    return { pkg, ok: true, ms: performance.now() - t0 };
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
};

const main = () => {
  const opts = parseArgs(process.argv.slice(2));
  const results = opts.suites.map((pkg) => {
    const res = runSuite(pkg, opts);
    if (res.ok) console.log(`  PASS phpurs-${res.pkg} (${Math.round(res.ms)} ms)`);
    else console.error(`  FAIL phpurs-${res.pkg} [${res.stage}]:\n${res.detail}`);
    return res;
  });
  const passed = results.filter((r) => r.ok).length;
  const failed = results.length - passed;
  console.log(`Library test suites: ${passed} passed, ${failed} failed.`);
  if (failed > 0) process.exit(1);
};

main();
