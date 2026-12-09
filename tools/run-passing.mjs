#!/usr/bin/env node
// Autonomous, zero-purs runner for the 382 vendored PureScript compiler passing
// fixtures (tests/passing/*.purs). Uses phpurs's embedded `mu` frontend with a
// pre-warmed `.mu-cache`, supports modular/bundle/both, --dev, OPcache JIT,
// parallel workers, and deterministic CI sharding (--shard K/N).
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = fileURLToPath(new URL('..', import.meta.url));
const passingDir = path.join(rootDir, 'tests/passing');
const runnerDir = path.join(rootDir, 'tests/runner');

// Fixtures excluded due to documented PHP runtime semantics (see docs/limitations.md).
const EXCLUDED_PHP_SEMANTICS = new Map([
  ['2136.purs', 'PHP integers are 64-bit platform ints, not signed 32-bit overflow'],
  ['4179.purs', 'PHP lazy loading does not throw cyclic InitializationError'],
  ['StringEdgeCases.purs', 'PHP strings are UTF-8, not UTF-16 code units with lone surrogates'],
  ['StringEscapes.purs', 'PHP strings are UTF-8, not UTF-16 surrogate pairs'],
]);

// Fixtures relying on upstream purs-only syntax/typechecker/deriving edge cases
// not yet supported by the embedded `mu` frontend.
const EXCLUDED_MU_FRONTEND = new Map([
  ['DerivingClause.purs', 'upstream purs deriving syntax'],
  ['DerivingContravariant.purs', 'upstream purs deriving syntax'],
  ['DerivingFunctorFromBi.purs', 'upstream purs deriving syntax'],
  ['DerivingFunctorFromPro.purs', 'upstream purs deriving syntax'],
  ['DerivingProfunctor.purs', 'upstream purs deriving syntax'],
  ['DerivingBifunctor.purs', 'mu: derive Bifunctor unsupported'],
  ['DerivingFoldable.purs', 'mu: derived Foldable record field order'],
  ['DerivingFunctor.purs', 'mu: derived Functor edge case'],
  ['DerivingFunctorFromContra.purs', 'mu: derived Functor contravariant edge case'],
  ['DerivingFunctorPrefersSimplerClasses.purs', 'mu: derive Bifunctor unsupported'],
  ['2197-1.purs', 'mu: qualified Prim synonym unification'],
  ['2626.purs', 'mu: typechecker edge case'],
  ['2803.purs', 'mu: typechecker edge case'],
  ['2941.purs', 'mu: skolem scoping edge case'],
  ['3238.purs', 'mu: fundep solving edge case'],
  ['3510.purs', 'mu: derive Eq on imported/local alias'],
  ['3595.purs', 'mu: qualified Unit unification'],
  ['4483.purs', 'mu: instance member check edge case'],
  ['4500.purs', 'mu: row Show solving edge case'],
  ['Ado.purs', 'mu: Ado Applicative constraint'],
  ['AppendInReverse.purs', 'mu: Symbol.Append reverse fundep'],
  ['BigFunction.purs', 'mu: 140-clause pattern-guard desugaring complexity'],
  ['BlockStringEdgeCases.purs', 'mu: triple-quote edge case'],
  ['Coercible.purs', 'mu: Coercible solving'],
  ['ConstraintInference.purs', 'mu: constraint inference'],
  ['ContextSimplification.purs', 'mu: context simplification'],
  ['DctorOperatorAlias.purs', 'mu: data constructor operator alias'],
  ['Do.purs', 'mu: partial case check inside do'],
  ['EntailsKindedType.purs', 'mu: kinded constraint entailment'],
  ['ExtendedInfixOperators.purs', 'mu: extended infix operator syntax'],
  ['FinalTagless.purs', 'mu: final tagless class lookup'],
  ['Generalization1.purs', 'mu: let generalization'],
  ['GenericsRep.purs', 'mu: GenericsRep edge case'],
  ['Let.purs', 'mu: partial case check in let'],
  ['MonadState.purs', 'mu: MonadState instance solving'],
  ['NestedRecordUpdate.purs', 'mu: nested record update'],
  ['NestedRecordUpdateWildcards.purs', 'mu: nested record update wildcards'],
  ['NewtypeClass.purs', 'mu: Newtype class deriving'],
  ['NumberLiterals.purs', 'mu: numeric literal syntax'],
  ['OptionalQualified.purs', 'mu: optional qualified do'],
  ['ParseTypeInt.purs', 'mu: type-level Int parsing'],
  ['PolykindBindingGroup2.purs', 'mu: polykind binding group'],
  ['PolykindInstanceDispatch.purs', 'mu: polykind instance dispatch'],
  ['QualifiedAdo.purs', 'mu: qualified ado'],
  ['RowPolyInstanceContext.purs', 'mu: row-polymorphic instance context'],
  ['RowsInInstanceContext.purs', 'mu: rows in instance context'],
  ['ScopedTypeVariables.purs', 'mu: scoped type variable skolem'],
  ['ShadowedTCOLet.purs', 'mu: partial case check in shadowed TCO let'],
  ['SolvingCompareInt.purs', 'mu: Prim.Int.Compare solving'],
  ['SolvingReflectable.purs', 'mu: Data.Reflectable Prim.Int'],
  ['TopLevelCase.purs', 'mu: partial case check in top-level case'],
  ['TransitiveImport.purs', 'mu: transitive instance import'],
  ['TransitiveImportUnnamedInstance.purs', 'mu: transitive unnamed instance import'],
  ['TypeOperators.purs', 'mu: type operator unification'],
  ['TypeSynonymInData.purs', 'mu: partial case check with type synonym'],
  ['TypeWildcards.purs', 'mu: type wildcard solving'],
  ['UnifyInTypeInstanceLookup.purs', 'mu: instance lookup unification'],
  ['Where.purs', 'mu: partial case check in where'],
  ['WildcardType.purs', 'mu: wildcard type unification'],
]);

const EXCLUDED = new Map([...EXCLUDED_PHP_SEMANTICS, ...EXCLUDED_MU_FRONTEND]);

const CORE_PACKAGES = [
  'assert',
  'prelude',
  'effect',
  'console',
  'arrays',
  'partial',
  'foldable-traversable',
  'st',
  'exceptions',
  'integers',
  'strings',
  'enums',
  'foreign',
  'foreign-object',
  'numbers',
  'refs',
  'unsafe-coerce',
  'functions',
  'unfoldable',
  'record',
];

const parseArgs = (argv) => {
  const defaultNative = path.join(rootDir, 'bin/phpurs-native');
  const defaultJs = path.join(rootDir, 'bin/phpurs.js');
  const opts = {
    bin: fs.existsSync(defaultNative) ? defaultNative : defaultJs,
    libRoot: path.resolve(rootDir, '..'),
    mode: 'modular', // modular | bundle | both
    dev: false,
    jit: false,
    shard: null, // { index, total }
    jobs: Math.max(1, Math.min(4, os.cpus().length)),
    filter: null,
    fixtures: [],
    timeoutMs: 90000,
    verbose: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--bin') opts.bin = path.resolve(argv[++i]);
    else if (a === '--lib-root') opts.libRoot = path.resolve(argv[++i]);
    else if (a === '--mode') opts.mode = argv[++i];
    else if (a === '--dev') opts.dev = true;
    else if (a === '--jit') opts.jit = true;
    else if (a === '--jobs' || a === '-j') opts.jobs = Math.max(1, Number(argv[++i]));
    else if (a === '--timeout-ms') opts.timeoutMs = Math.max(1000, Number(argv[++i]));
    else if (a === '--filter') opts.filter = argv[++i];
    else if (a === '--verbose') opts.verbose = true;
    else if (a === '--shard') {
      const m = /^(\d+)\/(\d+)$/.exec(argv[++i] ?? '');
      if (!m) throw new Error('--shard must be K/N (1-indexed, e.g. 1/4)');
      const index = Number(m[1]);
      const total = Number(m[2]);
      if (index < 1 || index > total) throw new Error(`Invalid shard ${index}/${total}`);
      opts.shard = { index, total };
    } else if (a === '-h' || a === '--help') {
      console.log(`Usage: node tools/run-passing.mjs [options] [fixture ...]
Options:
  --bin <path>        phpurs binary (default: bin/phpurs-native if present, else bin/phpurs.js)
  --lib-root <dir>    directory holding sibling phpurs-* checkouts (default: ..)
  --mode <m>          modular | bundle | both (default: modular)
  --dev               compile fixtures using --dev profile
  --jit               execute PHP with Zend OPcache JIT enabled
  --shard K/N         run deterministic 1-indexed shard K of N
  --jobs, -j <n>      parallel worker directories (default: min(4, cpus))
  --filter <substr>   only run fixtures containing substring
  --timeout-ms <ms>   per-step timeout (default: 30000)
  --verbose           print each passing fixture`);
      process.exit(0);
    } else if (a.startsWith('-')) {
      throw new Error(`Unknown option: ${a}`);
    } else {
      opts.fixtures.push(a);
    }
  }
  if (!['modular', 'bundle', 'both'].includes(opts.mode)) {
    throw new Error(`Invalid --mode ${opts.mode} (expected modular, bundle, or both)`);
  }
  return opts;
};

const selectFixtures = (opts) => {
  let files;
  if (opts.fixtures.length > 0) {
    files = opts.fixtures.map((arg) => {
      const candidates = [
        path.resolve(arg),
        path.join(passingDir, arg),
        path.join(passingDir, `${arg}.purs`),
      ];
      const found = candidates.find((c) => fs.existsSync(c) && c.endsWith('.purs'));
      if (!found) throw new Error(`Fixture not found: ${arg}`);
      return found;
    });
  } else {
    files = fs
      .readdirSync(passingDir)
      .filter((name) => name.endsWith('.purs'))
      .sort()
      .map((name) => path.join(passingDir, name));
  }
  if (opts.filter) {
    files = files.filter((f) => path.basename(f).includes(opts.filter));
  }
  if (opts.shard) {
    files = files.filter((_, idx) => idx % opts.shard.total === opts.shard.index - 1);
  }
  return files;
};

const writeRunnerManifest = (workDir, libRoot) => {
  const missing = CORE_PACKAGES.filter(
    (pkg) => !fs.existsSync(path.join(libRoot, `phpurs-${pkg}`)),
  );
  if (missing.length > 0) {
    throw new Error(
      `Missing sibling phpurs-* checkout(s) in ${libRoot}: ${missing.map((p) => `phpurs-${p}`).join(', ')}`,
    );
  }
  const spagoYaml = [
    'package:',
    '  name: runner',
    '  dependencies:',
    ...CORE_PACKAGES.map((p) => `    - ${p}`),
    'workspace:',
    '  packageSet:',
    '    registry: 73.3.0',
    '  extraPackages:',
    ...CORE_PACKAGES.flatMap((p) => [
      `    ${p}:`,
      `      path: ${JSON.stringify(path.join(libRoot, `phpurs-${p}`))}`,
    ]),
    '',
  ].join('\n');
  fs.writeFileSync(path.join(workDir, 'spago.yaml'), spagoYaml);

  // Rewrite relative local paths inside tests/runner/spago.lock to absolute paths
  // pointing at `libRoot`, and reuse tests/runner/.spago if present.
  const lockSrc = path.join(runnerDir, 'spago.lock');
  if (fs.existsSync(lockSrc)) {
    const lockJson = JSON.parse(fs.readFileSync(lockSrc, 'utf8'));
    if (lockJson.workspace?.extra_packages) {
      for (const pkg of CORE_PACKAGES) {
        if (lockJson.workspace.extra_packages[pkg]) {
          lockJson.workspace.extra_packages[pkg].path = path.join(libRoot, `phpurs-${pkg}`);
        }
      }
    }
    if (lockJson.packages) {
      for (const pkg of CORE_PACKAGES) {
        if (lockJson.packages[pkg]?.type === 'local') {
          lockJson.packages[pkg].path = path.join(libRoot, `phpurs-${pkg}`);
        }
      }
    }
    fs.writeFileSync(path.join(workDir, 'spago.lock'), JSON.stringify(lockJson, null, 2));
  }
  const spagoDir = path.join(runnerDir, '.spago');
  if (fs.existsSync(spagoDir)) {
    fs.symlinkSync(spagoDir, path.join(workDir, '.spago'));
  } else {
    const spagoBin = fs.existsSync(path.join(rootDir, 'node_modules/.bin/spago'))
      ? path.join(rootDir, 'node_modules/.bin/spago')
      : 'spago';
    const shimDir = path.join(workDir, '.purs-version-shim');
    fs.mkdirSync(shimDir, { recursive: true });
    fs.writeFileSync(path.join(shimDir, 'purs'), '#!/bin/sh\necho 0.15.16\n', { mode: 0o755 });
    const fetched = spawnSync(spagoBin, ['fetch'], {
      cwd: workDir,
      encoding: 'utf8',
      timeout: 180000,
      env: { ...process.env, PATH: `${shimDir}${path.delimiter}${process.env.PATH || ''}` },
    });
    fs.rmSync(shimDir, { recursive: true, force: true });
    if (fetched.status !== 0) {
      throw new Error(
        `spago fetch failed in passing workspace:\n${fetched.stderr || fetched.stdout}`,
      );
    }
  }
};

const warmMuCache = (baseDir, opts) => {
  fs.mkdirSync(path.join(baseDir, 'src'), { recursive: true });
  fs.writeFileSync(
    path.join(baseDir, 'src/Main.purs'),
    'module Main where\nimport Prelude\nimport Effect (Effect)\nmain :: Effect Unit\nmain = pure unit\n',
  );
  // Pre-warm .mu-cache across all core packages (no --main pruning).
  const res = spawnSync(opts.bin, ['--spago', '--output', 'output', '-q'], {
    cwd: baseDir,
    encoding: 'utf8',
    timeout: 120000,
  });
  if (res.status !== 0) {
    throw new Error(`Failed to pre-warm .mu-cache:\n${res.stdout}\n${res.stderr}`);
  }
  // Remove warmed Main cache artifacts so fixtures always compile fresh Main.
  fs.rmSync(path.join(baseDir, 'output/Main'), { recursive: true, force: true });
};

const phpFlags = (jit) =>
  jit
    ? ['-d', 'memory_limit=512M', '-d', 'opcache.enable_cli=1', '-d', 'opcache.jit=tracing']
    : ['-d', 'memory_limit=512M', '-d', 'opcache.enable_cli=0'];

const spawnAsync = (cmd, args, { cwd, timeout }) =>
  new Promise((resolve) => {
    const child = spawn(cmd, args, { cwd, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (d) => {
      stdout += d;
    });
    child.stderr.on('data', (d) => {
      stderr += d;
    });
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, timeout);
    child.on('error', (error) => {
      clearTimeout(timer);
      resolve({ status: -1, stdout, stderr, error });
    });
    child.on('close', (status) => {
      clearTimeout(timer);
      resolve({
        status,
        stdout,
        stderr,
        error: timedOut ? new Error(`Timed out after ${timeout} ms`) : undefined,
      });
    });
  });

const runOneFixture = async (workerDir, file, opts) => {
  const name = path.basename(file);
  const t0 = performance.now();
  const srcDir = path.join(workerDir, 'src');
  fs.rmSync(srcDir, { recursive: true, force: true });
  fs.mkdirSync(srcDir, { recursive: true });
  fs.copyFileSync(file, path.join(srcDir, 'Main.purs'));
  const stem = file.slice(0, -'.purs'.length);
  for (const ext of ['.php', '.js']) {
    if (fs.existsSync(stem + ext)) {
      fs.copyFileSync(stem + ext, path.join(srcDir, `Main${ext}`));
    }
  }
  if (fs.existsSync(stem) && fs.statSync(stem).isDirectory()) {
    fs.cpSync(stem, srcDir, { recursive: true });
  }
  // Clean stale Main PHP files while keeping warmed .mu-cache intact.
  fs.rmSync(path.join(workerDir, 'output/Main'), { recursive: true, force: true });

  const cliArgs = ['--spago', '--main', 'Main', '--output', 'output', '-q'];
  if (opts.dev) cliArgs.push('--dev');
  if (opts.mode === 'bundle') cliArgs.push('--bundle-only');
  else if (opts.mode === 'both') cliArgs.push('--bundle');

  const comp = await spawnAsync(opts.bin, cliArgs, {
    cwd: workerDir,
    timeout: opts.timeoutMs,
  });
  if (comp.error || comp.status !== 0) {
    return {
      ok: false,
      name,
      stage: 'compile',
      ms: performance.now() - t0,
      detail: comp.error ? comp.error.message : (comp.stderr || comp.stdout).trim(),
    };
  }

  const entrypoints =
    opts.mode === 'modular'
      ? ['output/Main/main.mod.php']
      : opts.mode === 'bundle'
        ? ['output/Main/main.bundle.php']
        : ['output/Main/main.mod.php', 'output/Main/main.bundle.php'];

  let firstOutput = null;
  for (const entry of entrypoints) {
    const run = await spawnAsync('php', [...phpFlags(opts.jit), entry], {
      cwd: workerDir,
      timeout: opts.timeoutMs,
    });
    if (run.error || run.status !== 0) {
      return {
        ok: false,
        name,
        stage: `php(${path.basename(entry)})`,
        ms: performance.now() - t0,
        detail: run.error ? run.error.message : (run.stderr || run.stdout).trim(),
      };
    }
    if (run.stdout.includes('Fail')) {
      return {
        ok: false,
        name,
        stage: `assert(${path.basename(entry)})`,
        ms: performance.now() - t0,
        detail: run.stdout.trim(),
      };
    }
    if (firstOutput === null) firstOutput = run.stdout;
    else if (run.stdout !== firstOutput) {
      return {
        ok: false,
        name,
        stage: 'modular-vs-bundle-parity',
        ms: performance.now() - t0,
        detail: `modular output != bundle output:\n--- modular ---\n${firstOutput}\n--- bundle ---\n${run.stdout}`,
      };
    }
  }
  return { ok: true, name, ms: performance.now() - t0 };
};

const main = async () => {
  const opts = parseArgs(process.argv.slice(2));
  if (!fs.existsSync(opts.bin)) throw new Error(`phpurs binary not found: ${opts.bin}`);
  const selected = selectFixtures(opts);
  const active = [];
  const skipped = [];
  for (const file of selected) {
    const name = path.basename(file);
    if (EXCLUDED.has(name)) skipped.push({ name, reason: EXCLUDED.get(name) });
    else active.push(file);
  }

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-passing-'));
  const tStart = performance.now();
  try {
    const baseDir = path.join(tmpRoot, 'base');
    fs.mkdirSync(baseDir, { recursive: true });
    writeRunnerManifest(baseDir, opts.libRoot);
    const tWarm0 = performance.now();
    warmMuCache(baseDir, opts);
    const warmMs = Math.round(performance.now() - tWarm0);

    const workerCount = Math.min(opts.jobs, Math.max(1, active.length));
    const workerDirs = [];
    for (let w = 0; w < workerCount; w += 1) {
      const wDir = path.join(tmpRoot, `w${w}`);
      fs.mkdirSync(wDir, { recursive: true });
      fs.copyFileSync(path.join(baseDir, 'spago.yaml'), path.join(wDir, 'spago.yaml'));
      if (fs.existsSync(path.join(baseDir, 'spago.lock'))) {
        fs.copyFileSync(path.join(baseDir, 'spago.lock'), path.join(wDir, 'spago.lock'));
      }
      const baseSpago = path.join(baseDir, '.spago');
      if (fs.existsSync(baseSpago)) {
        const target = fs.lstatSync(baseSpago).isSymbolicLink()
          ? fs.readlinkSync(baseSpago)
          : baseSpago;
        fs.symlinkSync(target, path.join(wDir, '.spago'));
      }
      fs.cpSync(path.join(baseDir, 'output/.mu-cache'), path.join(wDir, 'output/.mu-cache'), {
        recursive: true,
      });
      workerDirs.push(wDir);
    }

    let cursor = 0;
    const results = [];
    const runWorker = async (wDir) => {
      while (cursor < active.length) {
        const idx = cursor;
        cursor += 1;
        const r = await runOneFixture(wDir, active[idx], opts);
        results.push(r);
        if (opts.verbose && r.ok) {
          console.log(`  PASS ${r.name} (${Math.round(r.ms)} ms)`);
        } else if (!r.ok) {
          console.error(`  FAIL ${r.name} [${r.stage}] (${Math.round(r.ms)} ms):\n${r.detail}`);
        }
      }
    };
    await Promise.all(workerDirs.map(runWorker));

    const passed = results.filter((r) => r.ok);
    const failed = results.filter((r) => !r.ok);
    const totalSec = ((performance.now() - tStart) / 1000).toFixed(1);
    const slowest = [...results]
      .sort((a, b) => b.ms - a.ms)
      .slice(0, 5)
      .map((r) => `${r.name} (${Math.round(r.ms)}ms)`)
      .join(', ');
    const shardInfo = opts.shard ? ` shard=${opts.shard.index}/${opts.shard.total}` : '';
    const profileInfo = `${opts.dev ? 'dev' : 'release'} mode=${opts.mode} jit=${opts.jit ? 'on' : 'off'}`;
    console.log(
      `Passing fixtures (${profileInfo}${shardInfo}, warm=${warmMs}ms, total=${totalSec}s): ${passed.length} passed, ${failed.length} failed, ${skipped.length} skipped.`,
    );
    if (slowest) console.log(`Slowest: ${slowest}`);
    if (failed.length > 0) process.exit(1);
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
};

main().catch((err) => {
  console.error(`[run-passing] error: ${err.message}`);
  process.exit(1);
});
