// Thresholds, CLI parsing, baseline loading, code-size measurement, compile/sentinel
// checks, and Markdown summary formatting for `tools/test/ci-benchmark-guard.mjs`.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

export const M4_PRO_CAL_MS = 26.1;
export const M4_PRO_PROBE_COMPOSITE_MS = 19.2;
export const M4_PRO_PROBE_MEM_MS = 14.5;

export const DEFAULT_INCREMENTAL_CAPS = {
  maxWarmNoopMs: 10000,
  maxIncSingleMs: 15000,
  maxIncSharedMs: 20000,
};

export const LIBRARY_DEPS = [
  'foldable-traversable',
  'refs',
  'enums',
  'tailrec',
  'exceptions',
  'foreign-object',
  'functions',
  'integers',
  'lazy',
  'lists',
  'numbers',
  'ordered-collections',
  'record',
  'tuples',
  'unfoldable',
  'transformers',
  'identity',
  'newtype',
  'nonempty',
  'control',
];

export const PHP_JIT_FLAGS = [
  '-d',
  'xdebug.mode=off',
  '-d',
  'memory_limit=1G',
  '-d',
  'opcache.enable_cli=1',
  '-d',
  'opcache.file_update_protection=0',
  // Use tracing level 3 (`1253`: per-function type inference) with raised
  // trace/exit caps so all benchmarks stay JIT-compiled while avoiding
  // PHP 8.5 AArch64 level-4/level-5 interprocedural trace miscompilations.
  '-d',
  'opcache.jit_buffer_size=128M',
  '-d',
  'opcache.jit=1253',
  '-d',
  'opcache.jit_max_root_traces=8192',
  '-d',
  'opcache.jit_max_exit_counters=32767',
];

export const runCmd = (cmd, args, opts = {}) => {
  const t0 = performance.now();
  const res = spawnSync(cmd, args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, ...opts });
  return { ...res, wallMs: performance.now() - t0 };
};

export const dirSizeBytes = (rootPath, suffixes = null) => {
  if (!fs.existsSync(rootPath)) return 0;
  const st = fs.statSync(rootPath);
  if (st.isFile()) return st.size;
  let total = 0;
  const stack = [rootPath];
  while (stack.length > 0) {
    const dir = stack.pop();
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        stack.push(full);
      } else if (entry.isFile()) {
        if (!suffixes || suffixes.some((ext) => entry.name.endsWith(ext))) {
          total += fs.statSync(full).size;
        }
      }
    }
  }
  return total;
};

export const parseArgs = (argv, rootDir) => {
  const defaultNative = path.join(rootDir, 'bin/phpurs-native');
  const defaultJs = path.join(rootDir, 'bin/phpurs.js');
  const worktreePolypurs = path.resolve(rootDir, '../../polypurs-phpurs');
  const mainPolypurs = path.resolve(rootDir, '../../polypurs');
  const opts = {
    bin: fs.existsSync(defaultNative) ? defaultNative : defaultJs,
    baseCompiler: null,
    polypurs: fs.existsSync(worktreePolypurs) ? worktreePolypurs : mainPolypurs,
    baseline: null,
    writeBaseline: null,
    libRoot: path.resolve(rootDir, '..'),
    summaryFile: process.env.GITHUB_STEP_SUMMARY || null,
    jsonOut: null,
    rounds: 1,
    maxCompileReleaseMs: 90000,
    maxCompileDevMs: 60000,
    maxSingleModuleMs: 15000,
    maxWarmNoopMs: DEFAULT_INCREMENTAL_CAPS.maxWarmNoopMs,
    maxIncSingleMs: DEFAULT_INCREMENTAL_CAPS.maxIncSingleMs,
    maxIncSharedMs: DEFAULT_INCREMENTAL_CAPS.maxIncSharedMs,
    totalMultiplier: 3.5,
    caseMultiplier: 5.0,
    caseMinBaselineUs: 200,
    caseMinDeltaUs: 3000,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--bin') opts.bin = path.resolve(argv[++i]);
    else if (a === '--base-compiler') opts.baseCompiler = path.resolve(argv[++i]);
    else if (a === '--polypurs') opts.polypurs = path.resolve(argv[++i]);
    else if (a === '--baseline') opts.baseline = path.resolve(argv[++i]);
    else if (a === '--write-baseline') opts.writeBaseline = path.resolve(argv[++i]);
    else if (a === '--lib-root') opts.libRoot = path.resolve(argv[++i]);
    else if (a === '--summary-file') opts.summaryFile = path.resolve(argv[++i]);
    else if (a === '--json') opts.jsonOut = path.resolve(argv[++i]);
    else if (a === '--rounds') opts.rounds = Math.max(1, Number.parseInt(argv[++i], 10) || 1);
    else if (a === '-h' || a === '--help') {
      console.log(
        'Usage: node tools/test/ci-benchmark-guard.mjs [--bin <phpurs>] [--base-compiler <phpurs>] [--polypurs <dir>] [--baseline <file>] [--write-baseline <file>] [--lib-root <dir>] [--rounds <n>] [--summary-file <md>] [--json <file>]',
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
};

export const canonicalLabel = (label) =>
  String(label)
    .replace(/\s*\([^)]*\)\s*:?\s*$/, '')
    .replace(/:$/, '');

const resolveLegacyBaselinePath = (polypursDir) => {
  const resultsDir = path.join(polypursDir, 'docs/benchmark-results');
  if (fs.existsSync(resultsDir)) {
    const candidates = fs
      .readdirSync(resultsDir)
      .filter((name) => /^\d{4}-\d{2}-\d{2}-phpurs-(?:.*-)?full\d+\.json$/.test(name))
      .sort();
    if (candidates.length > 0) {
      return path.join(resultsDir, candidates[candidates.length - 1]);
    }
  }
  throw new Error(`No phpurs full baseline JSON found under ${resultsDir}; pass --baseline <file>`);
};

const extractCalibratedBaseline = (data) => {
  if (!data || typeof data !== 'object') return null;
  const cal = data.calibrated || data.universalCalibration || null;
  if (!cal || typeof cal !== 'object') return null;
  const hasAny =
    Number.isFinite(cal.compileReleaseNorm) ||
    Number.isFinite(cal.compileDevNorm) ||
    Number.isFinite(cal.runtimeAllNorm) ||
    Number.isFinite(cal.codeSizeReleaseBytes) ||
    Number.isFinite(cal.codeSizeDevBytes);
  return hasAny ? cal : null;
};

export const loadBaseline = (polypursDir, explicitBaseline = null) => {
  let explicitData = null;
  let calibrated = null;
  let suiteData = null;
  let baselinePath = null;

  if (explicitBaseline) {
    baselinePath = explicitBaseline;
    explicitData = JSON.parse(fs.readFileSync(explicitBaseline, 'utf8'));
    calibrated = extractCalibratedBaseline(explicitData);
    if ((explicitData.suite || explicitData.core_library)?.['php-pure']) {
      suiteData = explicitData;
    }
  }

  if (!suiteData) {
    const legacyPath = resolveLegacyBaselinePath(polypursDir);
    if (!baselinePath) baselinePath = legacyPath;
    suiteData = JSON.parse(fs.readFileSync(legacyPath, 'utf8'));
    if (!calibrated) calibrated = extractCalibratedBaseline(suiteData);
  }

  const pure = (suiteData.suite || suiteData.core_library)['php-pure'];
  const rawLabels = pure.library ? [...pure.labels, ...pure.library.labels] : [...pure.labels];
  const allLabels = rawLabels.map(canonicalLabel);
  const allTimesUs = pure.library
    ? [...pure.times_us, ...pure.library.times_us]
    : [...pure.times_us];
  const coreLabels = allLabels.slice(0, 14);
  const libLabels = allLabels.slice(14);
  const stableLibLabels = libLabels.slice(0, 89);
  const wipLibLabels = libLabels.slice(89);
  const caseMap = new Map(allLabels.map((l, i) => [l, allTimesUs[i]]));
  const coreMap = new Map(coreLabels.map((l) => [l, caseMap.get(l)]));
  const libMap = new Map(libLabels.map((l) => [l, caseMap.get(l)]));
  const sum = (xs) => xs.reduce((a, b) => a + b, 0);
  const coreUs = sum(coreLabels.map((l) => caseMap.get(l)));
  const stableLibUs = sum(stableLibLabels.map((l) => caseMap.get(l)));
  const wipLibUs = sum(wipLibLabels.map((l) => caseMap.get(l)));
  return {
    path: baselinePath,
    calibrated,
    allLabels,
    caseMap,
    coreLabels,
    coreMap,
    libLabels,
    stableLibLabels,
    wipLibLabels,
    libMap,
    coreTotalMs: coreUs / 1000,
    stable103TotalMs: (coreUs + stableLibUs) / 1000,
    wip40TotalMs: wipLibUs / 1000,
    all143TotalMs: (coreUs + stableLibUs + wipLibUs) / 1000,
  };
};

export const parseCompileOutput = (raw) => {
  const text = String(raw ?? '');
  const totalMatch = text.match(/^\[phpurs\] backend total: (\d+) ms$/m);
  const feMatch = text.match(/^\[phpurs\] mu frontend: (\d+) ms$/m);
  const optMatch = text.match(/^\[phpurs\] optimize \+ emit: (\d+) ms$/m);
  const muMatch = text.match(/^\[phpurs\] mu: (\d+) compiled, (\d+) cached \((\d+) total\)/m);
  const cacheMatch = text.match(/^\[phpurs\] cache: (\d+) hits, (\d+) misses, (\d+) stores\b/m);
  const profMatch = text.match(/^\[phpurs\] build-profile: (\{.+\})$/m);
  const rewriteWarnings = (text.match(/rewrite limit/gi) || []).length;
  const muTotal = muMatch ? Number(muMatch[3]) : null;
  return {
    backendTotalMs: totalMatch ? Number(totalMatch[1]) : null,
    frontendMs: feMatch ? Number(feMatch[1]) : null,
    optEmitMs: optMatch ? Number(optMatch[1]) : null,
    modulesTotal: muTotal,
    muCompiled: muMatch ? Number(muMatch[1]) : null,
    muCached: muMatch ? Number(muMatch[2]) : null,
    muTotal,
    cacheHits: cacheMatch ? Number(cacheMatch[1]) : null,
    cacheMisses: cacheMatch ? Number(cacheMatch[2]) : null,
    cacheStores: cacheMatch ? Number(cacheMatch[3]) : null,
    profile: profMatch ? JSON.parse(profMatch[1]) : null,
    rewriteWarnings,
  };
};

const isNonNegInt = (v) => typeof v === 'number' && Number.isInteger(v) && v >= 0;
const isPosInt = (v) => typeof v === 'number' && Number.isInteger(v) && v > 0;
const isNonNegNum = (v) => typeof v === 'number' && Number.isFinite(v) && v >= 0;

const normalizeIncrementalSample = (sample) => {
  if (!sample || typeof sample !== 'object') return null;
  const parsed = sample.parsed && typeof sample.parsed === 'object' ? sample.parsed : sample;
  const muTotal = parsed.muTotal ?? parsed.modulesTotal ?? null;
  const wallMs = sample.wallMs ?? parsed.wallMs ?? parsed.backendTotalMs ?? null;
  const profile = parsed.profile ?? null;
  const profileModules = Array.isArray(profile?.modules) ? profile.modules : null;
  const optimizedModules = profileModules
    ? profileModules.filter((m) => m && m.source === 'optimized')
    : null;
  return {
    muCompiled: parsed.muCompiled ?? null,
    muCached: parsed.muCached ?? null,
    muTotal,
    cacheHits: parsed.cacheHits ?? null,
    cacheMisses: parsed.cacheMisses ?? null,
    cacheStores: parsed.cacheStores ?? null,
    backendTotalMs: parsed.backendTotalMs ?? null,
    frontendMs: parsed.frontendMs ?? null,
    optEmitMs: parsed.optEmitMs ?? null,
    wallMs,
    rewriteWarnings: parsed.rewriteWarnings ?? 0,
    profile,
    optimizedModules,
  };
};

export const evaluateIncrementalChecks = ({
  warmNoop = null,
  entryLiteral = null,
  entryStructural = null,
  sharedUtility = null,
  devWarmNoop = null,
  opts = {},
} = {}) => {
  const maxWarmNoopMs = opts?.maxWarmNoopMs ?? DEFAULT_INCREMENTAL_CAPS.maxWarmNoopMs;
  const maxIncSingleMs = opts?.maxIncSingleMs ?? DEFAULT_INCREMENTAL_CAPS.maxIncSingleMs;
  const maxIncSharedMs = opts?.maxIncSharedMs ?? DEFAULT_INCREMENTAL_CAPS.maxIncSharedMs;
  const caps = { maxWarmNoopMs, maxIncSingleMs, maxIncSharedMs };

  const failures = [];
  const scenarios = [];
  const checks = {};

  const recordScenario = (name, mode, capMs, rawSample, optional, validateFn) => {
    const s = normalizeIncrementalSample(rawSample);
    const scFailures = [];

    if (!s) {
      if (optional) {
        const entry = {
          name,
          mode,
          capMs,
          skipped: true,
          ok: true,
          muCompiled: null,
          muCached: null,
          muTotal: null,
          cacheHits: null,
          cacheMisses: null,
          cacheStores: null,
          optimizedModules: null,
          backendTotalMs: null,
          frontendMs: null,
          optEmitMs: null,
          wallMs: null,
          failures: [],
        };
        scenarios.push(entry);
        checks[name] = entry;
        return;
      }
      scFailures.push(`Layer 1 incremental (${name}): missing build measurement`);
    } else {
      if (s.profile != null && s.profile.status != null && s.profile.status !== 'completed') {
        scFailures.push(
          `Layer 1 incremental (${name}): build-profile status is ${s.profile.status} (expected completed)`,
        );
      }
      if (s.rewriteWarnings > 0) {
        scFailures.push(
          `Layer 1 incremental (${name}): ${s.rewriteWarnings} rewrite-limit warning(s) detected`,
        );
      }
      if (!isPosInt(s.muTotal)) {
        scFailures.push(`Layer 1 incremental (${name}): missing or invalid muTotal (${s.muTotal})`);
      }
      validateFn(s, scFailures);
      if (s.wallMs != null) {
        if (!isNonNegNum(s.wallMs)) {
          scFailures.push(`Layer 2 incremental (${name}): invalid wall clock (${s.wallMs})`);
        } else if (s.wallMs > capMs) {
          scFailures.push(
            `Layer 2 incremental (${name}): wall clock ${Math.round(s.wallMs)} ms > ${capMs} ms cap`,
          );
        }
      }
    }

    for (const f of scFailures) failures.push(f);
    const entry = {
      name,
      mode,
      capMs,
      skipped: false,
      ok: scFailures.length === 0,
      muCompiled: s?.muCompiled ?? null,
      muCached: s?.muCached ?? null,
      muTotal: s?.muTotal ?? null,
      cacheHits: s?.cacheHits ?? null,
      cacheMisses: s?.cacheMisses ?? null,
      cacheStores: s?.cacheStores ?? null,
      optimizedModules: s?.optimizedModules ? s.optimizedModules.length : null,
      backendTotalMs: s?.backendTotalMs ?? null,
      frontendMs: s?.frontendMs ?? null,
      optEmitMs: s?.optEmitMs ?? null,
      wallMs: s?.wallMs ?? null,
      failures: scFailures,
    };
    scenarios.push(entry);
    checks[name] = entry;
  };

  recordScenario('warmNoop', 'Release', maxWarmNoopMs, warmNoop, false, (s, errs) => {
    if (!isNonNegInt(s.muCompiled) || s.muCompiled !== 0) {
      errs.push(`Layer 1 incremental (warmNoop): expected muCompiled === 0, got ${s.muCompiled}`);
    }
    if (!isNonNegInt(s.muCached) || (isPosInt(s.muTotal) && s.muCached !== s.muTotal)) {
      errs.push(
        `Layer 1 incremental (warmNoop): expected muCached === ${s.muTotal}, got ${s.muCached}`,
      );
    }
    if (!isNonNegInt(s.cacheMisses) || s.cacheMisses !== 0) {
      errs.push(`Layer 1 incremental (warmNoop): expected cacheMisses === 0, got ${s.cacheMisses}`);
    }
    if (!isNonNegInt(s.cacheStores) || s.cacheStores !== 0) {
      errs.push(`Layer 1 incremental (warmNoop): expected cacheStores === 0, got ${s.cacheStores}`);
    }
    if (s.optimizedModules !== null && s.optimizedModules.length > 0) {
      const sampleNames = s.optimizedModules
        .slice(0, 5)
        .map((m) => m.name || '<unknown>')
        .join(', ');
      errs.push(
        `Layer 1 incremental (warmNoop): expected 0 optimized modules in build-profile, got ${s.optimizedModules.length} (${sampleNames})`,
      );
    }
  });

  const warmNoopEntry = checks.warmNoop;
  const warmNoopActiveTotal =
    warmNoopEntry &&
    isNonNegInt(warmNoopEntry.cacheHits) &&
    isNonNegInt(warmNoopEntry.cacheMisses) &&
    isPosInt(warmNoopEntry.muTotal) &&
    warmNoopEntry.cacheHits + warmNoopEntry.cacheMisses > 0 &&
    warmNoopEntry.cacheHits + warmNoopEntry.cacheMisses <= warmNoopEntry.muTotal
      ? warmNoopEntry.cacheHits + warmNoopEntry.cacheMisses
      : null;

  const validateSingleEntry = (name) => (s, errs) => {
    if (!isNonNegInt(s.muCompiled) || s.muCompiled !== 1) {
      errs.push(`Layer 1 incremental (${name}): expected muCompiled === 1, got ${s.muCompiled}`);
    }
    if (!isNonNegInt(s.cacheMisses) || s.cacheMisses !== 1) {
      errs.push(`Layer 1 incremental (${name}): expected cacheMisses === 1, got ${s.cacheMisses}`);
    }
    const activeTotal = warmNoopActiveTotal ?? (isPosInt(s.muTotal) ? s.muTotal : null);
    if (!isNonNegInt(s.cacheHits) || (activeTotal != null && s.cacheHits !== activeTotal - 1)) {
      const expected = activeTotal != null ? activeTotal - 1 : 'activeTotal - 1';
      errs.push(
        `Layer 1 incremental (${name}): expected cacheHits === ${expected}, got ${s.cacheHits}`,
      );
    }
  };

  recordScenario(
    'entryLiteral',
    'Release',
    maxIncSingleMs,
    entryLiteral,
    false,
    validateSingleEntry('entryLiteral'),
  );

  recordScenario(
    'entryStructural',
    'Release',
    maxIncSingleMs,
    entryStructural,
    false,
    validateSingleEntry('entryStructural'),
  );

  recordScenario('sharedUtility', 'Release', maxIncSharedMs, sharedUtility, false, (s, errs) => {
    if (!isNonNegInt(s.muCompiled) || s.muCompiled !== 1) {
      errs.push(
        `Layer 1 incremental (sharedUtility): expected muCompiled === 1, got ${s.muCompiled}`,
      );
    }
    if (!isNonNegInt(s.cacheMisses) || s.cacheMisses < 1 || s.cacheMisses > 3) {
      errs.push(
        `Layer 1 incremental (sharedUtility): expected 1 <= cacheMisses <= 3, got ${s.cacheMisses}`,
      );
    }
  });

  recordScenario('devWarmNoop', '--dev', maxWarmNoopMs, devWarmNoop, true, (s, errs) => {
    if (!isNonNegInt(s.muCompiled) || s.muCompiled !== 0) {
      errs.push(
        `Layer 1 incremental (devWarmNoop): expected muCompiled === 0, got ${s.muCompiled}`,
      );
    }
    if (!isNonNegInt(s.cacheMisses) || s.cacheMisses !== 0) {
      errs.push(
        `Layer 1 incremental (devWarmNoop): expected cacheMisses === 0, got ${s.cacheMisses}`,
      );
    }
  });

  return {
    ok: failures.length === 0,
    caps,
    scenarios,
    checks,
    failures,
  };
};

export const checkCompileGuardrails = (
  rel,
  dev,
  opts,
  failures,
  warnings,
  entryModule = 'AppWip',
) => {
  const alerts = { release: false, dev: false };
  if (!rel.profile || rel.profile.status !== 'completed') {
    failures.push(
      `Layer 1: --profile-build status is ${rel.profile?.status ?? 'missing'} (expected completed)`,
    );
  }
  if (rel.rewriteWarnings > 0) {
    failures.push(
      `Layer 1: ${rel.rewriteWarnings} rewrite-limit warning(s) detected during ${entryModule} compile`,
    );
  }
  const emittedModules = rel.profile?.modules?.length ?? 0;
  if (emittedModules < 200) {
    failures.push(
      `Layer 1: expected >= 200 profiled modules for ${entryModule}, got ${emittedModules}`,
    );
  }
  for (const [label, metric] of Object.entries(rel.profile?.phases || {})) {
    if ((metric.failed || 0) > 0 || (metric.cancelled || 0) > 0) {
      failures.push(
        `Layer 1: build-profile phase ${label} had ${metric.failed} failed / ${metric.cancelled} cancelled`,
      );
    }
  }
  const slowestModules = (rel.profile?.modules || [])
    .map((m) => ({
      name: m.name,
      ms: Object.values(m.phases || {}).reduce((s, p) => s + (p.ms || 0), 0),
    }))
    .sort((a, b) => b.ms - a.ms);
  if (slowestModules[0] && slowestModules[0].ms > opts.maxSingleModuleMs) {
    failures.push(
      `Layer 2 compile: single module ${slowestModules[0].name} took ${slowestModules[0].ms.toFixed(0)} ms (> ${opts.maxSingleModuleMs} ms cap)`,
    );
    alerts.release = true;
  }
  if (rel.backendTotalMs > opts.maxCompileReleaseMs) {
    failures.push(
      `Layer 2 compile: Release total ${rel.backendTotalMs} ms > ${opts.maxCompileReleaseMs} ms cap`,
    );
    alerts.release = true;
  } else if (rel.backendTotalMs > opts.maxCompileReleaseMs / 2) {
    warnings.push(
      `Compile Release ${rel.backendTotalMs} ms exceeded 50% of cap (${opts.maxCompileReleaseMs} ms)`,
    );
    alerts.release = true;
  }
  if (dev.backendTotalMs > opts.maxCompileDevMs) {
    failures.push(
      `Layer 2 compile: --dev total ${dev.backendTotalMs} ms > ${opts.maxCompileDevMs} ms cap`,
    );
    alerts.dev = true;
  }
  if (dev.backendTotalMs > rel.backendTotalMs * 1.35) {
    failures.push(
      `Layer 1/2 compile: --dev (${dev.backendTotalMs} ms) is > 1.35x slower than Release (${rel.backendTotalMs} ms)`,
    );
    alerts.dev = true;
  }
  return { slowestModules, alerts };
};

export const checkCodegenSentinels = (outDir, entryModule = 'AppWip') => {
  const checks = [];
  const readMod = (mod) => fs.readFileSync(path.join(outDir, mod, 'index.php'), 'utf8');

  const tco = readMod('Test.TCO');
  checks.push({
    name: 'TCO loop emitted in Test.TCO',
    ok: /tco_loop_/.test(tco),
    detail: /tco_loop_/.test(tco) ? 'tco_loop_ present' : 'missing tco_loop_',
  });

  const ord = readMod('Data.Ord');
  const ordArityOk = /\\phpurs_adapt_fn\(\$__ret,\s*2\)/.test(ord);
  checks.push({
    name: 'Data.Ord passes static arity 2 to phpurs_adapt_fn',
    ok: ordArityOk,
    detail: ordArityOk
      ? 'dual-ABI closure identity preserved'
      : 'missing arity 2 on phpurs_adapt_fn',
  });

  const state = readMod('Test.StateMonad');
  const stateLoops = /tco_loop_/.test(state) || /for\s*\(|while\s*\(/.test(state);
  checks.push({
    name: 'State fusion lowers Test.StateMonad loop',
    ok: stateLoops,
    detail: stateLoops ? 'fused loop emitted' : 'no fused loop found',
  });

  const lazy = readMod('Test.LazyEvaluation');
  const lazyLoops = /tco_loop_/.test(lazy);
  checks.push({
    name: 'Thunk fusion lowers Test.LazyEvaluation loop',
    ok: lazyLoops,
    detail: lazyLoops ? 'tco_loop_ present' : 'missing tco_loop_',
  });

  const stRef = readMod('Test.STRefWrite10000');
  const stRefOk = /tco_eff_loop_/.test(stRef) && !/Control_Monad_Rec_Class_Loop/.test(stRef);
  checks.push({
    name: 'EffectLoops deforests PBO-inlined tailRecM in Test.STRefWrite10000',
    ok: stRefOk,
    detail: stRefOk
      ? 'tco_eff_loop_ with zero Loop allocations'
      : 'Loop allocation fallback detected',
  });

  // Syntax-check entrypoint + sentinel modules with `php -l`.
  const lintTargets = [
    path.join(outDir, `${entryModule}/main.mod.php`),
    path.join(outDir, 'runtime.php'),
    path.join(outDir, 'Data.Ord/index.php'),
    path.join(outDir, 'Test.TCO/index.php'),
    path.join(outDir, 'Test.ArraySortDescending10000/index.php'),
  ];
  let lintFail = null;
  for (const file of lintTargets) {
    const lint = runCmd('php', ['-l', file], { timeout: 10000 });
    if (lint.status !== 0) {
      lintFail = `${path.relative(outDir, file)}: ${(lint.stderr || lint.stdout).trim()}`;
      break;
    }
  }
  checks.push({
    name: `php -l clean on ${lintTargets.length} core/sentinel PHP files`,
    ok: lintFail === null,
    detail: lintFail || 'all syntax-clean',
  });

  return checks;
};

const fmtKiB = (bytes) => `${(bytes / 1024).toFixed(1)} KiB`;

export const formatSummaryMarkdown = (ctx) => {
  const { opts, cal, universal, codeSize, rel, relWallMs, dev, devWallMs } = ctx;
  const { baseline, runtime, caps, metrics, abEscalations, slowestModules, incremental } = ctx;
  const { failures, warnings, entryModule = 'AppWip' } = ctx;
  const nActual = runtime.totalCaseCount ?? baseline.allLabels.length;
  const nBase = baseline.allLabels.length;
  const nExtra = baseline.wipLibLabels.length;
  const pct = (actual, base) => `${(actual / (base * cal.scale)).toFixed(2)}x`;
  const initProbe = universal?.initialProbe;
  const probeLine = initProbe
    ? `\`${initProbe.kind}\` (cpu=\`${initProbe.cpu_ms.toFixed(1)} ms\`, mem=\`${initProbe.mem_ms.toFixed(1)} ms\`, composite=\`${initProbe.composite_ms.toFixed(1)} ms\`)`
    : 'n/a';
  const relNorm = universal?.compileRelease?.normMedianRatio;
  const devNorm = universal?.compileDev?.normMedianRatio;
  const rtNorm = universal?.runtimeAppWip?.normMedianRatio;

  const lines = [
    `## phpurs CI Benchmark & Compile Guardrails (\`polypurs\` ${nActual}/${nActual})`,
    '',
    `- **Status:** ${failures.length === 0 ? 'PASS' : `FAIL (${failures.length} violation(s))`}`,
    `- **Binary:** \`${path.basename(opts.bin)}\` · **Universal probe:** ${probeLine}`,
    `- **Runner scales (vs M4 Pro):** total \`${cal.scale.toFixed(2)}x\` (PHP \`${cal.phpScale.toFixed(2)}x\`, probe composite \`${cal.univCompositeScale.toFixed(2)}x\`), per-case mem-aware \`${cal.caseScale.toFixed(2)}x\` (probe mem \`${cal.univMemScale.toFixed(2)}x\`)`,
    `- **Oracles:** \`${nActual} / ${nActual}\` exact values validated (${nBase} baseline-matched)`,
    `- **Emitted PHP size (Layer 1):** Release \`${fmtKiB(codeSize.releaseBytes)}\` (${codeSize.releaseBytes} B) · \`--dev\` \`${fmtKiB(codeSize.devBytes)}\` (${codeSize.devBytes} B)`,
    '',
    `### Compile Time (\`${entryModule}\`, ${rel.modulesTotal} modules)`,
    '| Mode | `mu` frontend | Optimize + emit | Backend total | Wall clock | Norm ratio (vs probe) | Cap |',
    '|---|---:|---:|---:|---:|---:|---:|',
    `| Release | ${rel.frontendMs} ms | ${rel.optEmitMs} ms | **${rel.backendTotalMs} ms** | ${Math.round(relWallMs)} ms | ${relNorm != null ? `${relNorm.toFixed(2)}x` : '-'} | ${opts.maxCompileReleaseMs} ms |`,
    `| \`--dev\` | ${dev.frontendMs} ms | ${dev.optEmitMs} ms | **${dev.backendTotalMs} ms** | ${Math.round(devWallMs)} ms | ${devNorm != null ? `${devNorm.toFixed(2)}x` : '-'} | ${opts.maxCompileDevMs} ms |`,
    '',
    '### Runtime Summary (PHP OPcache JIT)',
    '| Group | Measured | Calibrated baseline | Ratio | Norm ratio (vs probe) | Cap |',
    '|---|---:|---:|---:|---:|---:|',
    `| 14 Core | ${runtime.coreMs.toFixed(2)} ms | ${(baseline.coreTotalMs * cal.scale).toFixed(2)} ms | ${pct(runtime.coreMs, baseline.coreTotalMs)} | - | - |`,
    `| 103 Stable (core + lib) | **${runtime.stable103Ms.toFixed(2)} ms** | ${(baseline.stable103TotalMs * cal.scale).toFixed(2)} ms | **${pct(runtime.stable103Ms, baseline.stable103TotalMs)}** | ${runtime.stable103NormRatio != null ? `${runtime.stable103NormRatio.toFixed(2)}x` : '-'} | ${caps.stable103CapMs.toFixed(0)} ms |`,
    `| ${nExtra} Macros | ${runtime.wip40Ms.toFixed(2)} ms | ${(baseline.wip40TotalMs * cal.scale).toFixed(2)} ms | ${pct(runtime.wip40Ms, baseline.wip40TotalMs)} | - | - |`,
    `| **Matched ${nBase}** | **${runtime.all143Ms.toFixed(2)} ms** | ${(baseline.all143TotalMs * cal.scale).toFixed(2)} ms | **${pct(runtime.all143Ms, baseline.all143TotalMs)}** | - | ${caps.all143CapMs.toFixed(0)} ms |`,
    `| **All ${nActual} (full suite)** | **${runtime.allActualMs.toFixed(2)} ms** | - | - | **${rtNorm != null ? `${rtNorm.toFixed(2)}x` : '-'}** | - |`,
    '',
  ];

  if (metrics && metrics.length > 0) {
    lines.push(
      '### Universal Guardrail Verdicts (Layer 1 & Layer 2)',
      '| Metric | Kind | Status | Ratio | Detail |',
      '|---|---|---|---:|---|',
      ...metrics.map(
        (m) =>
          `| \`${m.name}\` | ${m.kind} | **${String(m.status).toUpperCase()}** | ${m.ratio != null ? `${Number(m.ratio).toFixed(4)}x` : '-'} | ${m.reason} |`,
      ),
      '',
    );
  }

  if (abEscalations && abEscalations.length > 0) {
    lines.push(
      '### Pass-2 Paired Interleaved ABBA Escalations',
      '| Metric | Base median | Head median | Delta | Paired ratio | Pairs |',
      '|---|---:|---:|---:|---:|---:|',
      ...abEscalations.map(
        (ab) =>
          `| \`${ab.name}\` | ${ab.baseMedianMs.toFixed(2)} ms | ${ab.headMedianMs.toFixed(2)} ms | ${ab.deltaMs >= 0 ? '+' : ''}${ab.deltaMs.toFixed(2)} ms | **${ab.pairedMedianRatio.toFixed(4)}x** | ${ab.pairs} |`,
      ),
      '',
    );
  }

  lines.push(
    '### Highest Runtime Ratios (baseline >= 200 us)',
    '| Benchmark | Measured | Calibrated baseline | Ratio |',
    '|---|---:|---:|---:|',
    ...runtime.topRatios.map(
      (r) =>
        `| \`${r.label}\` | ${r.actualUs.toFixed(1)} us | ${(r.baseUs * cal.caseScale).toFixed(1)} us | ${r.ratio.toFixed(2)}x |`,
    ),
    '',
    '### Slowest Modules to Compile (Release)',
    '| Module | Compile time |',
    '|---|---:|',
    ...slowestModules.slice(0, 5).map((m) => `| \`${m.name}\` | ${m.ms.toFixed(1)} ms |`),
    '',
  );

  if (incremental && Array.isArray(incremental.scenarios) && incremental.scenarios.length > 0) {
    lines.push(
      '### Incremental Build & Cache Guardrails',
      '| Scenario | Mode | `mu` compiled / cached | Cache hits / misses / stores | Optimized mods | Wall clock | Cap | Status |',
      '|---|---|---:|---:|---:|---:|---:|---|',
      ...incremental.scenarios.map((sc) => {
        if (sc.skipped) {
          return `| \`${sc.name}\` | ${sc.mode} | - | - | - | - | ${sc.capMs} ms | SKIP |`;
        }
        const muCol =
          sc.muCompiled != null && sc.muTotal != null
            ? `${sc.muCompiled} / ${sc.muCached ?? sc.muTotal - sc.muCompiled} (${sc.muTotal})`
            : '-';
        const cacheCol =
          sc.cacheHits != null || sc.cacheMisses != null || sc.cacheStores != null
            ? `${sc.cacheHits ?? '-'} / ${sc.cacheMisses ?? '-'} / ${sc.cacheStores ?? '-'}`
            : '-';
        const optCol = sc.optimizedModules != null ? String(sc.optimizedModules) : '-';
        const wallCol = sc.wallMs != null ? `${Math.round(sc.wallMs)} ms` : '-';
        return `| \`${sc.name}\` | ${sc.mode} | ${muCol} | ${cacheCol} | ${optCol} | ${wallCol} | ${sc.capMs} ms | **${sc.ok ? 'PASS' : 'FAIL'}** |`;
      }),
      '',
    );
  }

  if (failures.length > 0) {
    lines.push('### Failures', ...failures.map((f) => `- FAIL: ${f}`), '');
  }
  if (warnings.length > 0) {
    lines.push('### Warnings', ...warnings.map((w) => `- WARN: ${w}`), '');
  }
  return lines.join('\n');
};
