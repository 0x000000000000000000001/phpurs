#!/usr/bin/env node
// Two-layer CI benchmark & compile-time guardrail powered by pinned altbak.pub.
//
// Layer 1 (deterministic, zero timing noise, blocking):
//   - Zero-purs compilation of altbak.pub AppAll (143 benchmarks) in Release and --dev
//   - --profile-build JSON integrity: status === "completed", 0 failed/cancelled spans,
//     0 rewrite-limit warnings in stderr, >= 200 emitted modules
//   - Structural codegen sentinels on hot emitted modules (TCO loop, Data.Ord dual-ABI
//     phpurs_adapt_fn arity, state/thunk fusion, zero `php -l` syntax errors)
//   - 100% exact oracle validation across all 143 benchmarks via altbak.pub/bin/benchmark/validate.py
//
// Layer 2 (runner-calibrated anti-explosion caps, blocking):
//   - Pure PHP JIT micro-calibration loop (M4 Pro reference = 26.1 ms)
//   - Compile-time ceiling (Release <= 90s, --dev <= 60s, single-module <= 15s)
//   - Runtime total ceiling (103 stable & 143 total <= 3.5x calibrated M4 Pro baseline)
//   - Per-benchmark explosion guard (for baseline >= 200 us: <= 5.0x calibrated baseline
//     AND delta <= 3000 us over calibrated baseline; catches 10x-20x targeted regressions
//     while remaining immune to shared CI runner jitter).
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = fileURLToPath(new URL('..', import.meta.url));
const M4_PRO_CAL_MS = 26.1;

const LIBRARY_DEPS = [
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

const PHP_JIT_FLAGS = [
  '-d',
  'xdebug.mode=off',
  '-d',
  'memory_limit=1G',
  '-d',
  'opcache.enable_cli=1',
  '-d',
  'opcache.file_update_protection=0',
  '-d',
  'opcache.jit_buffer_size=128M',
  '-d',
  'opcache.jit=1255',
];

const parseArgs = (argv) => {
  const defaultNative = path.join(rootDir, 'bin/phpurs-native');
  const defaultJs = path.join(rootDir, 'bin/phpurs.js');
  const opts = {
    bin: fs.existsSync(defaultNative) ? defaultNative : defaultJs,
    altbak: path.resolve(rootDir, '../../altbak.pub-phpurs'),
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
    else if (a === '--altbak') opts.altbak = path.resolve(argv[++i]);
    else if (a === '--lib-root') opts.libRoot = path.resolve(argv[++i]);
    else if (a === '--summary-file') opts.summaryFile = path.resolve(argv[++i]);
    else if (a === '--json') opts.jsonOut = path.resolve(argv[++i]);
    else if (a === '-h' || a === '--help') {
      console.log(
        'Usage: node tools/ci-benchmark-guard.mjs [--bin <phpurs>] [--altbak <dir>] [--lib-root <dir>] [--summary-file <md>] [--json <file>]',
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
};

const runCmd = (cmd, args, opts = {}) => {
  const t0 = performance.now();
  const res = spawnSync(cmd, args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, ...opts });
  return { ...res, wallMs: performance.now() - t0 };
};

const calibrateRunner = () => {
  const script = `
$fn = function(): int {
  $s = 0;
  for ($i = 0; $i < 5000000; $i++) {
    $s = ($s + (($i * 31) ^ ($i >> 3))) & 0x3fffffff;
  }
  return $s;
};
$fn(); $fn();
$best = 1e9;
for ($r = 0; $r < 7; $r++) {
  $t0 = hrtime(true);
  $res = $fn();
  $ms = (hrtime(true) - $t0) / 1e6;
  if ($ms < $best) $best = $ms;
}
echo json_encode(['cal_ms' => round($best, 3), 'checksum' => $res]);
`;
  const res = runCmd('php', [...PHP_JIT_FLAGS, '-r', script], { timeout: 30000 });
  if (res.status !== 0) {
    throw new Error(`PHP calibration failed: ${res.stderr || res.stdout}`);
  }
  const parsed = JSON.parse(res.stdout.trim());
  if (parsed.checksum !== 563673632) {
    throw new Error(`Unexpected calibration checksum: ${parsed.checksum}`);
  }
  const rawScale = parsed.cal_ms / M4_PRO_CAL_MS;
  const scale = Math.min(4.0, Math.max(1.0, rawScale));
  return { calMs: parsed.cal_ms, rawScale, scale };
};

const prepareWorkspace = (altbakDir, libRoot) => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-bench-guard-'));
  const srcOut = path.join(work, 'src');
  fs.cpSync(path.join(altbakDir, 'src'), srcOut, {
    recursive: true,
    filter: (p) => {
      const base = path.basename(p);
      return !(
        base === 'JsonTypedAst' ||
        base.startsWith('JsonTypedAst.') ||
        base === 'JsonDecoding' ||
        base.startsWith('JsonDecoding.')
      );
    },
  });

  // Build spago.yaml pointing phpurs-* extraPackages to libRoot and adding library deps.
  const yamlTemplate = fs.readFileSync(path.join(altbakDir, 'run/bak/php/spago.php.yaml'), 'utf8');
  let yaml = yamlTemplate.replace(/^(\s*path:\s*)"([^"\n]+)"/gm, (_m, prefix, rel) => {
    const base = path.basename(rel);
    if (base.startsWith('phpurs-')) {
      return `${prefix}${JSON.stringify(path.join(libRoot, base))}`;
    }
    return `${prefix}${JSON.stringify(path.resolve(altbakDir, rel))}`;
  });
  yaml = yaml.replace(
    /^(\s*cmd:\s*)"([^"\n]+)"/gm,
    (_m, prefix, rel) => `${prefix}${JSON.stringify(path.resolve(altbakDir, rel))}`,
  );
  const depMatch = yaml.match(/^  dependencies:\n((?:    - [^\n]+\n)*)/m);
  if (!depMatch) throw new Error('Cannot find package dependencies in spago.php.yaml');
  const existing = new Set([...depMatch[1].matchAll(/^    - ([^\n]+)$/gm)].map((m) => m[1]));
  const additions = LIBRARY_DEPS.filter((d) => !existing.has(d))
    .map((d) => `    - ${d}\n`)
    .join('');
  yaml =
    yaml.slice(0, depMatch.index + depMatch[0].length) +
    additions +
    yaml.slice(depMatch.index + depMatch[0].length);
  fs.writeFileSync(path.join(work, 'spago.yaml'), yaml);

  // Reuse cached .spago + spago.lock from altbak if present locally; otherwise run `spago fetch`.
  const cachedDir = path.join(altbakDir, 'run/bak/php/modes/pure-wip-included');
  const cachedSpago = path.join(cachedDir, '.spago');
  const cachedLock = path.join(cachedDir, 'spago.lock');
  if (fs.existsSync(cachedSpago) && fs.existsSync(cachedLock)) {
    fs.symlinkSync(cachedSpago, path.join(work, '.spago'));
    fs.copyFileSync(cachedLock, path.join(work, 'spago.lock'));
  } else {
    const spagoBin = fs.existsSync(path.join(rootDir, 'node_modules/.bin/spago'))
      ? path.join(rootDir, 'node_modules/.bin/spago')
      : 'spago';
    const shimDir = path.join(work, '.purs-version-shim');
    fs.mkdirSync(shimDir, { recursive: true });
    fs.writeFileSync(path.join(shimDir, 'purs'), '#!/bin/sh\necho 0.15.16\n', { mode: 0o755 });
    const fetched = runCmd(spagoBin, ['fetch'], {
      cwd: work,
      timeout: 180000,
      env: { ...process.env, PATH: `${shimDir}${path.delimiter}${process.env.PATH || ''}` },
    });
    fs.rmSync(shimDir, { recursive: true, force: true });
    if (fetched.status !== 0) {
      throw new Error(`spago fetch failed:\n${fetched.stderr || fetched.stdout}`);
    }
  }
  return work;
};

const parseCompileOutput = (raw) => {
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

const loadBaseline = (altbakDir) => {
  const baselinePath = path.join(
    altbakDir,
    'docs/benchmark-results/2026-12-09-phpurs-v1-full146.json',
  );
  const data = JSON.parse(fs.readFileSync(baselinePath, 'utf8'));
  const pure = data.core_library['php-pure'];
  const coreMap = new Map(pure.labels.map((l, i) => [l, pure.times_us[i]]));
  const libLabels = pure.library.labels;
  const libMap = new Map(libLabels.map((l, i) => [l, pure.library.times_us[i]]));
  return {
    coreLabels: pure.labels,
    coreMap,
    libLabels,
    stableLibLabels: libLabels.slice(0, 89),
    wipLibLabels: libLabels.slice(89),
    libMap,
    coreTotalMs: pure.times_us.reduce((a, b) => a + b, 0) / 1000,
    stable103TotalMs:
      (pure.times_us.reduce((a, b) => a + b, 0) +
        pure.library.times_us.slice(0, 89).reduce((a, b) => a + b, 0)) /
      1000,
    wip40TotalMs: pure.library.times_us.slice(89).reduce((a, b) => a + b, 0) / 1000,
    all143TotalMs:
      (pure.times_us.reduce((a, b) => a + b, 0) +
        pure.library.times_us.reduce((a, b) => a + b, 0)) /
      1000,
  };
};

const checkCodegenSentinels = (outDir) => {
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

  // Syntax-check entrypoint + sentinel modules with `php -l`.
  const lintTargets = [
    path.join(outDir, 'AppAll/main.mod.php'),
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

const main = () => {
  const opts = parseArgs(process.argv.slice(2));
  if (!fs.existsSync(opts.bin)) throw new Error(`Missing phpurs binary: ${opts.bin}`);
  if (!fs.existsSync(path.join(opts.altbak, 'src/AppAll.purs'))) {
    throw new Error(`Invalid --altbak checkout: ${opts.altbak}`);
  }

  const failures = [];
  const warnings = [];
  const cal = calibrateRunner();
  console.log(
    `Runner calibration: ${cal.calMs.toFixed(1)} ms (M4 Pro ref ${M4_PRO_CAL_MS} ms, scale=${cal.scale.toFixed(2)}x)`,
  );

  const baseline = loadBaseline(opts.altbak);
  const work = prepareWorkspace(opts.altbak, opts.libRoot);

  try {
    const isJsBin = opts.bin.endsWith('.js');
    const invoke = (extraArgs) =>
      runCmd(
        isJsBin ? process.execPath : opts.bin,
        isJsBin ? [opts.bin, ...extraArgs] : extraArgs,
        {
          cwd: work,
          timeout: 180000,
        },
      );

    // 1. Cold Release compile with --profile-build
    const relRes = invoke([
      '--spago',
      '--no-cache',
      '--profile-build',
      '--main',
      'AppAll',
      '--output',
      'output',
    ]);
    if (relRes.status !== 0) {
      throw new Error(
        `AppAll Release compile failed (${relRes.status}):\n${relRes.stderr.slice(-2000)}`,
      );
    }
    const rel = parseCompileOutput(`${relRes.stderr}\n${relRes.stdout}`);
    console.log(
      `Compile Release (AppAll, ${rel.modulesTotal} mods): backend=${rel.backendTotalMs} ms (mu=${rel.frontendMs} ms, opt+emit=${rel.optEmitMs} ms, wall=${Math.round(relRes.wallMs)} ms)`,
    );

    // Layer 1 profile invariants
    if (!rel.profile || rel.profile.status !== 'completed') {
      failures.push(
        `Layer 1: --profile-build status is ${rel.profile?.status ?? 'missing'} (expected completed)`,
      );
    }
    if (rel.rewriteWarnings > 0) {
      failures.push(
        `Layer 1: ${rel.rewriteWarnings} rewrite-limit warning(s) detected during AppAll compile`,
      );
    }
    const emittedModules = rel.profile?.modules?.length ?? 0;
    if (emittedModules < 200) {
      failures.push(`Layer 1: expected >= 200 profiled modules for AppAll, got ${emittedModules}`);
    }
    let failedSpans = 0;
    for (const [label, metric] of Object.entries(rel.profile?.phases || {})) {
      if ((metric.failed || 0) > 0 || (metric.cancelled || 0) > 0) {
        failedSpans += (metric.failed || 0) + (metric.cancelled || 0);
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

    // 2. Cold --dev compile
    const devRes = invoke([
      '--spago',
      '--no-cache',
      '--dev',
      '--main',
      'AppAll',
      '--output',
      'output-dev',
    ]);
    if (devRes.status !== 0) {
      throw new Error(
        `AppAll --dev compile failed (${devRes.status}):\n${devRes.stderr.slice(-2000)}`,
      );
    }
    const dev = parseCompileOutput(`${devRes.stderr}\n${devRes.stdout}`);
    console.log(
      `Compile --dev   (AppAll, ${dev.modulesTotal} mods): backend=${dev.backendTotalMs} ms (mu=${dev.frontendMs} ms, opt+emit=${dev.optEmitMs} ms, wall=${Math.round(devRes.wallMs)} ms)`,
    );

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

    // Layer 1 structural codegen sentinels
    const sentinels = checkCodegenSentinels(path.join(work, 'output'));
    for (const s of sentinels) {
      console.log(`  [${s.ok ? 'PASS' : 'FAIL'}] ${s.name}: ${s.detail}`);
      if (!s.ok) failures.push(`Layer 1 sentinel: ${s.name} (${s.detail})`);
    }

    // 3. Execute AppAll under PHP JIT & validate ALL 143 exact oracles via altbak.pub/bin/benchmark/validate.py
    const opcacheDir = path.join(work, 'opcache');
    fs.mkdirSync(opcacheDir, { recursive: true });
    const execRes = runCmd(
      'php',
      [
        ...PHP_JIT_FLAGS,
        '-d',
        `opcache.file_cache=${opcacheDir}`,
        path.join(work, 'output/AppAll/main.mod.php'),
      ],
      { cwd: work, timeout: 180000 },
    );
    if (execRes.status !== 0) {
      throw new Error(
        `PHP execution failed (${execRes.status}):\n${(execRes.stderr || execRes.stdout).slice(-2000)}`,
      );
    }

    const valScript = `
import json, sys
sys.path.insert(0, ${JSON.stringify(path.join(opts.altbak, 'bin/benchmark'))})
from validate import validate_output
data = sys.stdin.read()
res = validate_output(data, 'pure', include_library=True)
print(json.dumps(res))
`;
    const valRes = runCmd('python3', ['-B', '-c', valScript], {
      input: execRes.stdout,
      timeout: 30000,
    });
    if (valRes.status !== 0) {
      throw new Error(`Oracle validation failed:\n${valRes.stderr || valRes.stdout}`);
    }
    const validated = JSON.parse(valRes.stdout);
    const actualCoreMs = validated.times_us.reduce((a, b) => a + b, 0) / 1000;
    const actualStableLibMs =
      validated.library.times_us.slice(0, 89).reduce((a, b) => a + b, 0) / 1000;
    const actualWipLibMs = validated.library.times_us.slice(89).reduce((a, b) => a + b, 0) / 1000;
    const actualStable103Ms = actualCoreMs + actualStableLibMs;
    const actualAll143Ms = actualStable103Ms + actualWipLibMs;

    const stable103CapMs = Math.max(
      450,
      baseline.stable103TotalMs * cal.scale * opts.totalMultiplier,
    );
    const all143CapMs = Math.max(1500, baseline.all143TotalMs * cal.scale * opts.totalMultiplier);

    console.log(
      `Runtime (143/143 oracles PASS): core=${actualCoreMs.toFixed(2)} ms | stable103=${actualStable103Ms.toFixed(2)} ms (cap ${stable103CapMs.toFixed(0)} ms) | all143=${actualAll143Ms.toFixed(2)} ms (cap ${all143CapMs.toFixed(0)} ms)`,
    );

    if (actualStable103Ms > stable103CapMs) {
      failures.push(
        `Layer 2 runtime: 103 stable total ${actualStable103Ms.toFixed(2)} ms > ${stable103CapMs.toFixed(0)} ms cap (calibrated baseline ${(baseline.stable103TotalMs * cal.scale).toFixed(1)} ms)`,
      );
    }
    if (actualAll143Ms > all143CapMs) {
      failures.push(
        `Layer 2 runtime: 143 total ${actualAll143Ms.toFixed(2)} ms > ${all143CapMs.toFixed(0)} ms cap (calibrated baseline ${(baseline.all143TotalMs * cal.scale).toFixed(1)} ms)`,
      );
    }

    // Per-benchmark explosion guard
    const rows = [];
    validated.labels.forEach((label, i) => {
      rows.push({ label, actualUs: validated.times_us[i], baseUs: baseline.coreMap.get(label) });
    });
    validated.library.labels.forEach((label, i) => {
      rows.push({
        label,
        actualUs: validated.library.times_us[i],
        baseUs: baseline.libMap.get(label),
      });
    });

    const perCaseExplosions = [];
    for (const r of rows) {
      const calBase = r.baseUs * cal.scale;
      r.ratio = r.actualUs / calBase;
      if (
        r.baseUs >= opts.caseMinBaselineUs &&
        r.actualUs > calBase * opts.caseMultiplier &&
        r.actualUs - calBase > opts.caseMinDeltaUs
      ) {
        perCaseExplosions.push(r);
        failures.push(
          `Layer 2 runtime explosion: ${r.label} = ${r.actualUs.toFixed(1)} us vs calibrated baseline ${calBase.toFixed(1)} us (${r.ratio.toFixed(2)}x > ${opts.caseMultiplier}x cap)`,
        );
      }
    }

    const topSlowest = [...rows].sort((a, b) => b.actualUs - a.actualUs).slice(0, 6);
    const topRatios = [...rows]
      .filter((r) => r.baseUs >= opts.caseMinBaselineUs)
      .sort((a, b) => b.ratio - a.ratio)
      .slice(0, 6);

    const summaryMd = [
      `## phpurs CI Benchmark & Compile Guardrails (\`altbak.pub\` 143/143)`,
      '',
      `- **Status:** ${failures.length === 0 ? '✅ PASS' : `❌ FAIL (${failures.length} violation(s))`}`,
      `- **Binary:** \`${path.basename(opts.bin)}\` · **Runner scale:** \`${cal.scale.toFixed(2)}×\` (calibration \`${cal.calMs.toFixed(1)} ms\` vs M4 Pro \`${M4_PRO_CAL_MS} ms\`)`,
      `- **Oracles:** \`143 / 143\` exact values validated`,
      '',
      `### Compile Time (\`AppAll\`, ${rel.modulesTotal} modules)`,
      '| Mode | `mu` frontend | Optimize + emit | Backend total | Wall clock | Cap |',
      '|---|---:|---:|---:|---:|---:|',
      `| Release | ${rel.frontendMs} ms | ${rel.optEmitMs} ms | **${rel.backendTotalMs} ms** | ${Math.round(relRes.wallMs)} ms | ${opts.maxCompileReleaseMs} ms |`,
      `| \`--dev\` | ${dev.frontendMs} ms | ${dev.optEmitMs} ms | **${dev.backendTotalMs} ms** | ${Math.round(devRes.wallMs)} ms | ${opts.maxCompileDevMs} ms |`,
      '',
      '### Runtime Summary (PHP OPcache JIT)',
      '| Group | Measured | Calibrated baseline | Ratio | Cap |',
      '|---|---:|---:|---:|---:|',
      `| 14 Core | ${actualCoreMs.toFixed(2)} ms | ${(baseline.coreTotalMs * cal.scale).toFixed(2)} ms | ${(actualCoreMs / (baseline.coreTotalMs * cal.scale)).toFixed(2)}× | — |`,
      `| 103 Stable (core + lib) | **${actualStable103Ms.toFixed(2)} ms** | ${(baseline.stable103TotalMs * cal.scale).toFixed(2)} ms | **${(actualStable103Ms / (baseline.stable103TotalMs * cal.scale)).toFixed(2)}×** | ${stable103CapMs.toFixed(0)} ms |`,
      `| 40 WIP macros | ${actualWipLibMs.toFixed(2)} ms | ${(baseline.wip40TotalMs * cal.scale).toFixed(2)} ms | ${(actualWipLibMs / (baseline.wip40TotalMs * cal.scale)).toFixed(2)}× | — |`,
      `| **All 143** | **${actualAll143Ms.toFixed(2)} ms** | ${(baseline.all143TotalMs * cal.scale).toFixed(2)} ms | **${(actualAll143Ms / (baseline.all143TotalMs * cal.scale)).toFixed(2)}×** | ${all143CapMs.toFixed(0)} ms |`,
      '',
      '### Highest Runtime Ratios (baseline >= 200 μs)',
      '| Benchmark | Measured | Calibrated baseline | Ratio |',
      '|---|---:|---:|---:|',
      ...topRatios.map(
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

    if (opts.summaryFile) {
      fs.appendFileSync(opts.summaryFile, `${summaryMd}\n`);
    }
    if (opts.jsonOut) {
      fs.writeFileSync(
        opts.jsonOut,
        JSON.stringify(
          {
            ok: failures.length === 0,
            calibration: cal,
            compile: { release: rel, dev, slowestModules: slowestModules.slice(0, 10) },
            sentinels,
            runtime: {
              coreMs: actualCoreMs,
              stable103Ms: actualStable103Ms,
              wip40Ms: actualWipLibMs,
              all143Ms: actualAll143Ms,
              topSlowest,
              topRatios,
            },
            failures,
            warnings,
          },
          null,
          2,
        ) + '\n',
      );
    }

    if (failures.length > 0) {
      console.error('\nBENCHMARK GUARD FAILED:');
      for (const f of failures) console.error(`  - ${f}`);
      process.exit(1);
    }
    console.log(
      '\nPASS: all Layer 1 deterministic invariants and Layer 2 compile/runtime guardrails passed.',
    );
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
};

main();
