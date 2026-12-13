#!/usr/bin/env node
// Run sibling `phpurs-*` PureScript library test suites autonomously using
// phpurs's embedded `mu` frontend (zero `purs` fork required).
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { runSpagoFetch } from './spago-helper.mjs';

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

const SPECIAL_REPOS = new Set([
  'phpurs-starter',
  'phpurs-bundle-example',
  'phpurs-registry',
  'phpurs-math',
]);

const discoverAllSuites = (libRoot) =>
  fs
    .readdirSync(libRoot, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && entry.name.startsWith('phpurs-'))
    .filter((entry) => !SPECIAL_REPOS.has(entry.name))
    .filter((entry) => fs.existsSync(path.join(libRoot, entry.name, 'test')))
    .map((entry) => entry.name.replace(/^phpurs-/, ''))
    .sort();

const parseArgs = (argv) => {
  const defaultNative = path.join(rootDir, 'bin/phpurs-native');
  const defaultJs = path.join(rootDir, 'bin/phpurs.js');
  const opts = {
    bin: fs.existsSync(defaultNative) ? defaultNative : defaultJs,
    libRoot: path.resolve(rootDir, '..'),
    suites: [],
    all: false,
    jit: false,
    dev: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--bin') opts.bin = path.resolve(argv[++i]);
    else if (a === '--lib-root') opts.libRoot = path.resolve(argv[++i]);
    else if (a === '--all') opts.all = true;
    else if (a === '--jit') opts.jit = true;
    else if (a === '--dev') opts.dev = true;
    else if (a === '-h' || a === '--help') {
      console.log(
        'Usage: node tools/test/run-library-tests.mjs [--bin <phpurs>] [--lib-root <dir>] [--all] [--jit] [--dev] [pkg ...]',
      );
      process.exit(0);
    } else if (a.startsWith('-')) {
      throw new Error(`Unknown option: ${a}`);
    } else {
      opts.suites.push(a);
    }
  }
  if (opts.all) opts.suites = discoverAllSuites(opts.libRoot);
  else if (opts.suites.length === 0) opts.suites = DEFAULT_SUITES;
  return opts;
};

const rewriteExtraPackagesToLocal = (yamlText, libRoot) => {
  let out = yamlText.replace(/\.\.\/phpurs-/g, `${libRoot}/phpurs-`);
  out = out.replace(
    /^([ \t]*)git:\s*"https:\/\/github\.com\/0x000000000000000000001\/(phpurs-[a-z0-9-]+)\.git"\r?\n[ \t]*ref:\s*"[^"]*"/gm,
    (_m, indent, repo) => {
      const localPath = path.join(libRoot, repo);
      if (fs.existsSync(localPath)) {
        return `${indent}path: "${localPath}"`;
      }
      return _m;
    },
  );
  return out;
};

const runSuite = (pkg, opts) => {
  const pkgDir = path.join(opts.libRoot, `phpurs-${pkg}`);
  if (!fs.existsSync(pkgDir)) {
    return { pkg, ok: false, stage: 'missing', detail: `Missing checkout ${pkgDir}` };
  }
  const hasMain =
    fs.existsSync(path.join(pkgDir, 'test/Main.purs')) ||
    fs.existsSync(path.join(pkgDir, 'test/Test/Main.purs'));
  if (!hasMain) {
    return { pkg, ok: false, stage: 'missing-test', detail: `No test entry in ${pkgDir}` };
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), `phpurs-libtest-${pkg}-`));
  const t0 = performance.now();
  try {
    const yamlSrc = path.join(pkgDir, 'spago.yaml');
    const yamlText = rewriteExtraPackagesToLocal(fs.readFileSync(yamlSrc, 'utf8'), opts.libRoot);
    fs.writeFileSync(path.join(tmp, 'spago.yaml'), yamlText);
    fs.symlinkSync(path.join(pkgDir, 'src'), path.join(tmp, 'src'));
    fs.symlinkSync(path.join(pkgDir, 'test'), path.join(tmp, 'test'));

    const fetched = runSpagoFetch({ cwd: tmp, rootDir, timeout: 120000 });
    if (fetched.status !== 0) {
      return {
        pkg,
        ok: false,
        stage: 'spago-fetch',
        ms: performance.now() - t0,
        detail: (fetched.stderr || fetched.stdout || String(fetched.error)).trim(),
      };
    }

    const ffiTest = path.join(tmp, 'test/ffi.php');
    if (fs.existsSync(ffiTest)) {
      const ffiRun = spawnSync('php', ['-d', 'memory_limit=512M', ffiTest], {
        cwd: tmp,
        encoding: 'utf8',
        timeout: 30000,
      });
      if (ffiRun.status !== 0) {
        return {
          pkg,
          ok: false,
          stage: 'php(test/ffi.php)',
          ms: performance.now() - t0,
          detail: (ffiRun.stderr || ffiRun.stdout).trim(),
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
        timeout: 60000,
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
      if (pkg === 'aff' && !run.stdout.includes('ALL TESTS FINISHED')) {
        return {
          pkg,
          ok: false,
          stage: `php(${path.basename(entry)})`,
          ms: performance.now() - t0,
          detail: `Expected "ALL TESTS FINISHED" in output, got:\n${run.stdout.slice(-400)}`,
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
