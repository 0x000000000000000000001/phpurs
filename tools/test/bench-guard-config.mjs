// Thresholds, CLI parsing, baseline loading, compile/sentinel checks,
// and Markdown summary formatting for `tools/test/ci-benchmark-guard.mjs`.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

export const M4_PRO_CAL_MS = 26.1;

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
  // trace/exit caps so all 148 benchmarks stay JIT-compiled while avoiding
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

export const parseArgs = (argv, rootDir) => {
  const defaultNative = path.join(rootDir, 'bin/phpurs-native');
  const defaultJs = path.join(rootDir, 'bin/phpurs.js');
  const worktreePolypurs = path.resolve(rootDir, '../../polypurs-phpurs');
  const mainPolypurs = path.resolve(rootDir, '../../polypurs');
  const opts = {
    bin: fs.existsSync(defaultNative) ? defaultNative : defaultJs,
    polypurs: fs.existsSync(worktreePolypurs) ? worktreePolypurs : mainPolypurs,
    baseline: null,
    libRoot: path.resolve(rootDir, '..'),
    summaryFile: process.env.GITHUB_STEP_SUMMARY || null,
    jsonOut: null,
    maxCompileReleaseMs: 90000,
    maxCompileDevMs: 60000,
    maxSingleModuleMs: 15000,
    totalMultiplier: 3.5,
    caseMultiplier: 5.0,
    caseMinBaselineUs: 200,
    caseMinDeltaUs: 3000,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--bin') opts.bin = path.resolve(argv[++i]);
    else if (a === '--polypurs') opts.polypurs = path.resolve(argv[++i]);
    else if (a === '--baseline') opts.baseline = path.resolve(argv[++i]);
    else if (a === '--lib-root') opts.libRoot = path.resolve(argv[++i]);
    else if (a === '--summary-file') opts.summaryFile = path.resolve(argv[++i]);
    else if (a === '--json') opts.jsonOut = path.resolve(argv[++i]);
    else if (a === '-h' || a === '--help') {
      console.log(
        'Usage: node tools/test/ci-benchmark-guard.mjs [--bin <phpurs>] [--polypurs <dir>] [--baseline <file>] [--lib-root <dir>] [--summary-file <md>] [--json <file>]',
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

const resolveBaselinePath = (polypursDir, explicitBaseline) => {
  if (explicitBaseline) return explicitBaseline;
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

export const loadBaseline = (polypursDir, explicitBaseline = null) => {
  const baselinePath = resolveBaselinePath(polypursDir, explicitBaseline);
  const data = JSON.parse(fs.readFileSync(baselinePath, 'utf8'));
  const pure = (data.suite || data.core_library)['php-pure'];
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
  const totalMatch = raw.match(/^\[phpurs\] backend total: (\d+) ms$/m);
  const feMatch = raw.match(/^\[phpurs\] mu frontend: (\d+) ms$/m);
  const optMatch = raw.match(/^\[phpurs\] optimize \+ emit: (\d+) ms$/m);
  const muMatch = raw.match(/^\[phpurs\] mu: (\d+) compiled, \d+ cached \((\d+) total\)/m);
  const profMatch = raw.match(/^\[phpurs\] build-profile: (\{.+\})$/m);
  const rewriteWarnings = (raw.match(/rewrite limit/gi) || []).length;
  return {
    backendTotalMs: totalMatch ? Number(totalMatch[1]) : null,
    frontendMs: feMatch ? Number(feMatch[1]) : null,
    optEmitMs: optMatch ? Number(optMatch[1]) : null,
    modulesTotal: muMatch ? Number(muMatch[2]) : null,
    profile: profMatch ? JSON.parse(profMatch[1]) : null,
    rewriteWarnings,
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
  }
  if (rel.backendTotalMs > opts.maxCompileReleaseMs) {
    failures.push(
      `Layer 2 compile: Release total ${rel.backendTotalMs} ms > ${opts.maxCompileReleaseMs} ms cap`,
    );
  } else if (rel.backendTotalMs > opts.maxCompileReleaseMs / 2) {
    warnings.push(
      `Compile Release ${rel.backendTotalMs} ms exceeded 50% of cap (${opts.maxCompileReleaseMs} ms)`,
    );
  }
  if (dev.backendTotalMs > opts.maxCompileDevMs) {
    failures.push(
      `Layer 2 compile: --dev total ${dev.backendTotalMs} ms > ${opts.maxCompileDevMs} ms cap`,
    );
  }
  if (dev.backendTotalMs > rel.backendTotalMs * 1.35) {
    failures.push(
      `Layer 1/2 compile: --dev (${dev.backendTotalMs} ms) is > 1.35x slower than Release (${rel.backendTotalMs} ms)`,
    );
  }
  return slowestModules;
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

export const formatSummaryMarkdown = (ctx) => {
  const { opts, cal, rel, relWallMs, dev, devWallMs, baseline, runtime, caps } = ctx;
  const { slowestModules, failures, warnings, entryModule = 'AppWip' } = ctx;
  const nTotal = baseline.allLabels.length;
  const nExtra = baseline.wipLibLabels.length;
  const pct = (actual, base) => `${(actual / (base * cal.scale)).toFixed(2)}×`;
  return [
    `## phpurs CI Benchmark & Compile Guardrails (\`polypurs\` ${nTotal}/${nTotal})`,
    '',
    `- **Status:** ${failures.length === 0 ? '✅ PASS' : `❌ FAIL (${failures.length} violation(s))`}`,
    `- **Binary:** \`${path.basename(opts.bin)}\` · **Runner scale:** \`${cal.scale.toFixed(2)}×\` (calibration \`${cal.calMs.toFixed(1)} ms\` vs M4 Pro \`${M4_PRO_CAL_MS} ms\`)`,
    `- **Oracles:** \`${nTotal} / ${nTotal}\` exact values validated`,
    '',
    `### Compile Time (\`${entryModule}\`, ${rel.modulesTotal} modules)`,
    '| Mode | `mu` frontend | Optimize + emit | Backend total | Wall clock | Cap |',
    '|---|---:|---:|---:|---:|---:|',
    `| Release | ${rel.frontendMs} ms | ${rel.optEmitMs} ms | **${rel.backendTotalMs} ms** | ${Math.round(relWallMs)} ms | ${opts.maxCompileReleaseMs} ms |`,
    `| \`--dev\` | ${dev.frontendMs} ms | ${dev.optEmitMs} ms | **${dev.backendTotalMs} ms** | ${Math.round(devWallMs)} ms | ${opts.maxCompileDevMs} ms |`,
    '',
    '### Runtime Summary (PHP OPcache JIT)',
    '| Group | Measured | Calibrated baseline | Ratio | Cap |',
    '|---|---:|---:|---:|---:|',
    `| 14 Core | ${runtime.coreMs.toFixed(2)} ms | ${(baseline.coreTotalMs * cal.scale).toFixed(2)} ms | ${pct(runtime.coreMs, baseline.coreTotalMs)} | - |`,
    `| 103 Stable (core + lib) | **${runtime.stable103Ms.toFixed(2)} ms** | ${(baseline.stable103TotalMs * cal.scale).toFixed(2)} ms | **${pct(runtime.stable103Ms, baseline.stable103TotalMs)}** | ${caps.stable103CapMs.toFixed(0)} ms |`,
    `| ${nExtra} Macros | ${runtime.wip40Ms.toFixed(2)} ms | ${(baseline.wip40TotalMs * cal.scale).toFixed(2)} ms | ${pct(runtime.wip40Ms, baseline.wip40TotalMs)} | - |`,
    `| **All ${nTotal}** | **${runtime.all143Ms.toFixed(2)} ms** | ${(baseline.all143TotalMs * cal.scale).toFixed(2)} ms | **${pct(runtime.all143Ms, baseline.all143TotalMs)}** | ${caps.all143CapMs.toFixed(0)} ms |`,
    '',
    '### Highest Runtime Ratios (baseline >= 200 μs)',
    '| Benchmark | Measured | Calibrated baseline | Ratio |',
    '|---|---:|---:|---:|',
    ...runtime.topRatios.map(
      (r) =>
        `| \`${r.label}\` | ${r.actualUs.toFixed(1)} μs | ${(r.baseUs * cal.scale).toFixed(1)} μs | ${r.ratio.toFixed(2)}× |`,
    ),
    '',
    '### Slowest Modules to Compile (Release)',
    '| Module | Compile time |',
    '|---|---:|',
    ...slowestModules.slice(0, 5).map((m) => `| \`${m.name}\` | ${m.ms.toFixed(1)} ms |`),
    '',
    ...(failures.length > 0 ? ['### Failures', ...failures.map((f) => `- ❌ ${f}`), ''] : []),
    ...(warnings.length > 0 ? ['### Warnings', ...warnings.map((w) => `- ⚠️ ${w}`), ''] : []),
  ].join('\n');
};
