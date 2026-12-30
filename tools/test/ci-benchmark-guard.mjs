#!/usr/bin/env node
// Two-layer, two-pass CI benchmark & compile-time guardrail powered by pinned polypurs.
//
// Layer 1 (deterministic, 0% timing noise, blocking):
//   - Zero-purs compilation of polypurs full pure suite (AppWip, or legacy AppAll) in Release and --dev
//   - --profile-build JSON integrity: status === "completed", 0 failed/cancelled spans,
//     0 rewrite-limit warnings in stderr, >= 200 emitted modules
//   - Structural codegen sentinels on hot emitted modules (TCO loop, Data.Ord dual-ABI
//     phpurs_adapt_fn arity, state/thunk fusion, zero `php -l` syntax errors)
//   - Emitted PHP code size tracking (+2% warn / +5% fail when calibrated baseline exists)
//   - 100% exact oracle validation across all AppWip benchmarks via polypurs/bin/benchmark/validate.py
//   - Incremental `.mu-cache` + `.phpurs-cache` invariants (warm no-op, entry literal/structural
//     edits, shared utility edit, and `--dev` warm no-op) with generous Layer 2 wall-clock caps
//
// Layer 2 (universal ~50 ms C11 multi-profile runner probe + unified thresholds):
//   - Interleaved before/after Release compile, --dev compile, and AppWip runtime
//   - Pass 1 (normalized ratios): +5% warn, +10% runtime fail, +15% compile fail when
//     calibrated baseline exists; safe fallback ceilings for legacy docs/benchmark-results/ files
//   - Pass 2 (conditional paired interleaved ABBA escalation via --base-compiler):
//     triggered ONLY when Pass 1 crosses alert (+5%/+10%), strict +5% blocking gate,
//     zero CI overhead when Pass 1 is green.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  LIBRARY_DEPS,
  M4_PRO_CAL_MS,
  M4_PRO_PROBE_COMPOSITE_MS,
  M4_PRO_PROBE_MEM_MS,
  PHP_JIT_FLAGS,
  canonicalLabel,
  checkCodegenSentinels,
  checkCompileGuardrails,
  dirSizeBytes,
  evaluateIncrementalChecks,
  formatSummaryMarkdown,
  loadBaseline,
  parseArgs,
  parseCompileOutput,
  runCmd,
} from './bench-guard-config.mjs';
import { runSpagoFetch } from './spago-helper.mjs';

const rootDir = fileURLToPath(new URL('../..', import.meta.url));

const calibrateRunner = (initialProbe) => {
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
  const phpScale = Math.min(4.0, Math.max(1.0, rawScale));
  const univCompositeScale = initialProbe?.composite_ms
    ? Math.min(4.0, Math.max(1.0, initialProbe.composite_ms / M4_PRO_PROBE_COMPOSITE_MS))
    : 1.0;
  const univMemScale = initialProbe?.mem_ms
    ? Math.min(4.0, Math.max(1.0, initialProbe.mem_ms / M4_PRO_PROBE_MEM_MS))
    : 1.0;
  // Total runtime caps use the slower of PHP CPU calibration and universal C11
  // composite (CPU+memory); per-case caps also account for memory-bound skew
  // (e.g. GitHub Actions x86_64 DRAM vs Apple M4 Pro unified memory).
  const scale = Math.max(phpScale, univCompositeScale);
  const caseScale = Math.max(scale, univMemScale);
  return {
    calMs: parsed.cal_ms,
    rawScale,
    phpScale,
    univCompositeScale,
    univMemScale,
    scale,
    caseScale,
  };
};

const prepareWorkspace = (polypursDir, libRoot) => {
  const isUnified = fs.existsSync(path.join(polypursDir, 'bin/benchmark/cases.json'));
  const hasLegacyAppAll = fs.existsSync(path.join(polypursDir, 'src/AppAll.purs'));
  if (!isUnified && !hasLegacyAppAll) {
    throw new Error(
      `Invalid --polypurs checkout (missing bin/benchmark/cases.json and src/AppAll.purs): ${polypursDir}`,
    );
  }
  const entryModule = isUnified ? 'AppWip' : 'AppAll';
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-bench-guard-'));
  const srcOut = path.join(work, 'src');
  fs.cpSync(path.join(polypursDir, 'src'), srcOut, {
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

  if (isUnified) {
    const genScript = `
import pathlib, sys
sys.path.insert(0, ${JSON.stringify(path.join(polypursDir, 'bin/benchmark'))})
from status_suite import generate_suite_module, suite_plan
plan = suite_plan('php', include_wip=True, mode='pure')
pathlib.Path(${JSON.stringify(path.join(srcOut, 'AppWip.purs'))}).write_text(
    generate_suite_module(plan['cases'], module_name='AppWip', mode='pure')
)
`;
    const genRes = runCmd('python3', ['-B', '-c', genScript], { cwd: polypursDir, timeout: 30000 });
    if (genRes.status !== 0) {
      throw new Error(`Failed to generate AppWip.purs:\n${genRes.stderr || genRes.stdout}`);
    }
  }

  // Build spago.yaml pointing phpurs-* extraPackages to libRoot and adding library deps.
  const yamlTemplate = fs.readFileSync(
    path.join(polypursDir, 'run/bak/php/spago.php.yaml'),
    'utf8',
  );
  let yaml = yamlTemplate.replace(/^(\s*path:\s*)"([^"\n]+)"/gm, (_m, prefix, rel) => {
    const base = path.basename(rel);
    if (base.startsWith('phpurs-')) {
      return `${prefix}${JSON.stringify(path.join(libRoot, base))}`;
    }
    return `${prefix}${JSON.stringify(path.resolve(polypursDir, rel))}`;
  });
  yaml = yaml.replace(
    /^(\s*cmd:\s*)"([^"\n]+)"/gm,
    (_m, prefix, rel) => `${prefix}${JSON.stringify(path.resolve(polypursDir, rel))}`,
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

  // Reuse cached .spago + spago.lock from polypurs if present locally; otherwise run `spago fetch`.
  const cachedDir = ['pure-wip-included', 'stable', 'pure-stable']
    .map((name) => path.join(polypursDir, 'run/bak/php/modes', name))
    .find(
      (dir) =>
        fs.existsSync(path.join(dir, '.spago')) && fs.existsSync(path.join(dir, 'spago.lock')),
    );
  if (cachedDir) {
    fs.symlinkSync(path.join(cachedDir, '.spago'), path.join(work, '.spago'));
    fs.copyFileSync(path.join(cachedDir, 'spago.lock'), path.join(work, 'spago.lock'));
  } else {
    const fetched = runSpagoFetch({ cwd: work, rootDir, timeout: 180000 });
    if (fetched.status !== 0) {
      throw new Error(`spago fetch failed:\n${fetched.stderr || fetched.stdout}`);
    }
  }
  return { work, entryModule, isUnified };
};

const extractValidatedTimings = (validated) => {
  const rawLabels = validated.library
    ? [...validated.labels, ...validated.library.labels]
    : [...validated.labels];
  const allLabels = rawLabels.map(canonicalLabel);
  const allTimesUs = validated.library
    ? [...validated.times_us, ...validated.library.times_us]
    : [...validated.times_us];
  const allActualMs = allTimesUs.reduce((a, b) => a + b, 0) / 1000;
  return { allLabels, allTimesUs, allActualMs };
};

const runAndValidateBenchmarks = (
  work,
  polypursDir,
  entryModule,
  isUnified,
  outDirName = 'output',
) => {
  const opcacheDir = path.join(work, `opcache-${outDirName}`);
  fs.mkdirSync(opcacheDir, { recursive: true });
  const execRes = runCmd(
    'php',
    [
      ...PHP_JIT_FLAGS,
      '-d',
      `opcache.file_cache=${opcacheDir}`,
      path.join(work, `${outDirName}/${entryModule}/main.mod.php`),
    ],
    { cwd: work, timeout: 180000 },
  );
  if (execRes.status !== 0) {
    throw new Error(
      `PHP execution failed (${execRes.status}):\n${(execRes.stderr || execRes.stdout).slice(-2000)}`,
    );
  }

  const validateCall = isUnified
    ? "validate_output(data, 'pure')"
    : "validate_output(data, 'pure', include_library=True)";
  const valScript = `
import json, sys
sys.path.insert(0, ${JSON.stringify(path.join(polypursDir, 'bin/benchmark'))})
from validate import validate_output
data = sys.stdin.read()
res = ${validateCall}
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
  const timings = extractValidatedTimings(validated);
  return { validated, timings, wallMs: execRes.wallMs };
};

const evaluateRuntimeGuardrails = (
  validated,
  baseline,
  cal,
  opts,
  probeMedianMs,
  failures,
  warnings,
) => {
  const sum = (xs) => xs.reduce((a, b) => a + b, 0);
  const { allLabels, allTimesUs, allActualMs } = extractValidatedTimings(validated);
  const actualMap = new Map(allLabels.map((label, i) => [label, allTimesUs[i]]));

  const missingActual = baseline.allLabels.filter((l) => !Number.isFinite(actualMap.get(l)));
  if (missingActual.length > 0) {
    failures.push(
      `Layer 1 runtime: missing ${missingActual.length} benchmark timing(s) (${missingActual.slice(0, 5).join(', ')})`,
    );
  }
  const newCases = allLabels.filter((l) => !Number.isFinite(baseline.caseMap.get(l)));
  if (newCases.length > 0) {
    warnings.push(
      `Legacy baseline lacks ${newCases.length} newer benchmark(s) (${newCases.slice(0, 5).join(', ')}); oracles verified 100%, excluded from legacy baseline sum`,
    );
  }

  const coreMs = sum(baseline.coreLabels.map((l) => actualMap.get(l))) / 1000;
  const stableLibMs = sum(baseline.stableLibLabels.map((l) => actualMap.get(l))) / 1000;
  const wip40Ms = sum(baseline.wipLibLabels.map((l) => actualMap.get(l))) / 1000;
  const stable103Ms = coreMs + stableLibMs;
  const all143Ms = stable103Ms + wip40Ms;
  const stable103NormRatio =
    probeMedianMs && probeMedianMs > 0 ? Number((stable103Ms / probeMedianMs).toFixed(6)) : null;

  const stable103CapMs = Math.max(
    450,
    baseline.stable103TotalMs * cal.scale * opts.totalMultiplier,
  );
  const all143CapMs = Math.max(1500, baseline.all143TotalMs * cal.scale * opts.totalMultiplier);

  const nTotal = allLabels.length;
  const nBase = baseline.allLabels.length;
  console.log(
    `Runtime (${nTotal}/${nTotal} oracles PASS, ${nBase} baseline-matched): core=${coreMs.toFixed(2)} ms | stable103=${stable103Ms.toFixed(2)} ms (cap ${stable103CapMs.toFixed(0)} ms) | matched${nBase}=${all143Ms.toFixed(2)} ms (cap ${all143CapMs.toFixed(0)} ms) | full${nTotal}=${allActualMs.toFixed(2)} ms`,
  );

  let legacyAlert = false;
  if (!Number.isFinite(stable103Ms) || stable103Ms > stable103CapMs) {
    failures.push(
      `Layer 2 runtime: 103 stable total ${stable103Ms.toFixed(2)} ms > ${stable103CapMs.toFixed(0)} ms cap (calibrated baseline ${(baseline.stable103TotalMs * cal.scale).toFixed(1)} ms)`,
    );
    legacyAlert = true;
  }
  if (!Number.isFinite(all143Ms) || all143Ms > all143CapMs) {
    failures.push(
      `Layer 2 runtime: ${nBase} matched total ${all143Ms.toFixed(2)} ms > ${all143CapMs.toFixed(0)} ms cap (calibrated baseline ${(baseline.all143TotalMs * cal.scale).toFixed(1)} ms)`,
    );
    legacyAlert = true;
  }

  const rows = allLabels
    .map((label, i) => ({
      label,
      actualUs: allTimesUs[i],
      baseUs: baseline.caseMap.get(label),
    }))
    .filter((r) => Number.isFinite(r.baseUs));

  for (const r of rows) {
    const calBase = r.baseUs * cal.caseScale;
    r.ratio = r.actualUs / calBase;
    if (
      r.baseUs >= opts.caseMinBaselineUs &&
      r.actualUs > calBase * opts.caseMultiplier &&
      r.actualUs - calBase > opts.caseMinDeltaUs
    ) {
      failures.push(
        `Layer 2 runtime explosion: ${r.label} = ${r.actualUs.toFixed(1)} us vs calibrated baseline ${calBase.toFixed(1)} us (${r.ratio.toFixed(2)}x > ${opts.caseMultiplier}x cap)`,
      );
      legacyAlert = true;
    }
  }

  const topSlowest = [...rows].sort((a, b) => b.actualUs - a.actualUs).slice(0, 6);
  const topRatios = [...rows]
    .filter((r) => r.baseUs >= opts.caseMinBaselineUs)
    .sort((a, b) => b.ratio - a.ratio)
    .slice(0, 6);

  return {
    runtime: {
      totalCaseCount: nTotal,
      matchedCaseCount: nBase,
      newCases,
      coreMs,
      stable103Ms,
      stable103NormRatio,
      wip40Ms,
      all143Ms,
      allActualMs,
      topSlowest,
      topRatios,
    },
    caps: { stable103CapMs, all143CapMs },
    legacyAlert,
  };
};

const stripPayload = (measurement) => {
  const { payload: _ignored, ...rest } = measurement;
  return rest;
};

const runCompiler = (
  binPath,
  work,
  entryModule,
  label,
  extraArgs = [],
  { noCache = false } = {},
) => {
  const isJsBin = binPath.endsWith('.js');
  const fullArgs = [
    '--spago',
    ...(noCache ? ['--no-cache'] : []),
    '--main',
    entryModule,
    ...extraArgs,
  ];
  const res = runCmd(
    isJsBin ? process.execPath : binPath,
    isJsBin ? [binPath, ...fullArgs] : fullArgs,
    { cwd: work, timeout: 180000 },
  );
  if (res.status !== 0) {
    throw new Error(
      `${entryModule} ${label} compile failed (${res.status}):\n${res.stderr.slice(-2000)}`,
    );
  }
  const parsed = parseCompileOutput(`${res.stderr}\n${res.stdout}`);
  return { parsed, wallMs: res.wallMs };
};

const mutateStringLiteral = (source, preferredNeedle, replacement, fallbackScopeRegex = null) => {
  if (source.includes(preferredNeedle)) {
    return source.replace(preferredNeedle, replacement);
  }
  const region = fallbackScopeRegex ? source.match(fallbackScopeRegex) : null;
  if (region) {
    const start = region.index;
    const mutatedRegion = region[0].replace(/"([^"\n]+)"/, '"$1 [inc-guard]"');
    if (mutatedRegion !== region[0]) {
      return source.slice(0, start) + mutatedRegion + source.slice(start + region[0].length);
    }
  }
  const fallback = source.replace(/log\s+"([^"\n]+)"/, 'log "$1 [inc-guard]"');
  if (fallback !== source) return fallback;
  throw new Error(`Could not find a string literal to mutate (preferred: ${preferredNeedle})`);
};

const runIncrementalChecks = (binPath, work, entryModule, opts) => {
  const entryPath = path.join(work, 'src', `${entryModule}.purs`);
  const benchPath = [
    path.join(work, 'src/common/Bench.purs'),
    path.join(work, 'src/Bench.purs'),
  ].find((p) => fs.existsSync(p));

  const origEntry = fs.existsSync(entryPath) ? fs.readFileSync(entryPath, 'utf8') : null;
  const origBench = benchPath ? fs.readFileSync(benchPath, 'utf8') : null;
  let entryModified = false;
  let benchModified = false;

  try {
    const warmNoop = runCompiler(binPath, work, entryModule, 'Incremental warmNoop', [
      '--profile-build',
      '--output',
      'output',
    ]);

    const devWarmNoop = fs.existsSync(path.join(work, 'output-dev'))
      ? runCompiler(binPath, work, entryModule, 'Incremental devWarmNoop', [
          '--dev',
          '--profile-build',
          '--output',
          'output-dev',
        ])
      : null;

    if (origEntry == null) {
      throw new Error(`Missing entry module source for incremental checks: ${entryPath}`);
    }

    const entryLiteralSrc = mutateStringLiteral(
      origEntry,
      '"Preparing benchmark fixtures outside the measured actions..."',
      '"Preparing benchmark fixtures outside the measured actions [inc-guard]..."',
    );
    fs.writeFileSync(entryPath, entryLiteralSrc);
    entryModified = true;
    const entryLiteral = runCompiler(binPath, work, entryModule, 'Incremental entryLiteral', [
      '--profile-build',
      '--output',
      'output',
    ]);

    const entryStructuralSrc = `${entryLiteralSrc.trimEnd()}\n\nincGuardMarker :: Int\nincGuardMarker = 42\n`;
    fs.writeFileSync(entryPath, entryStructuralSrc);
    const entryStructural = runCompiler(binPath, work, entryModule, 'Incremental entryStructural', [
      '--profile-build',
      '--output',
      'output',
    ]);

    let sharedUtility = null;
    if (benchPath && origBench != null) {
      const benchMutated = mutateStringLiteral(
        origBench,
        '"Batch iterations: "',
        '"Batch iterations [inc-guard]: "',
        /runBench\s*::[\s\S]*?(?=\nrunBenchSync|\n$)/,
      );
      fs.writeFileSync(benchPath, benchMutated);
      benchModified = true;
      sharedUtility = runCompiler(binPath, work, entryModule, 'Incremental sharedUtility', [
        '--profile-build',
        '--output',
        'output',
      ]);
    }

    return evaluateIncrementalChecks({
      warmNoop,
      entryLiteral,
      entryStructural,
      sharedUtility,
      devWarmNoop,
      opts,
    });
  } finally {
    if (entryModified && origEntry != null) {
      fs.writeFileSync(entryPath, origEntry);
    }
    if (benchModified && benchPath && origBench != null) {
      fs.writeFileSync(benchPath, origBench);
    }
  }
};

const main = async () => {
  const opts = parseArgs(process.argv.slice(2), rootDir);
  if (!fs.existsSync(opts.bin)) throw new Error(`Missing phpurs binary: ${opts.bin}`);
  if (opts.baseCompiler && !fs.existsSync(opts.baseCompiler)) {
    throw new Error(`Missing --base-compiler binary: ${opts.baseCompiler}`);
  }
  if (
    !fs.existsSync(path.join(opts.polypurs, 'bin/benchmark/cases.json')) &&
    !fs.existsSync(path.join(opts.polypurs, 'src/AppAll.purs'))
  ) {
    throw new Error(`Invalid --polypurs checkout: ${opts.polypurs}`);
  }

  const calibratorPath = path.join(opts.polypurs, 'bin/ci/calibrator.mjs');
  if (!fs.existsSync(calibratorPath)) {
    throw new Error(`Missing universal calibrator module: ${calibratorPath}`);
  }
  const { runUniversalProbe, measureInterleaved, runPairedAB, evaluateMetric, DEFAULT_THRESHOLDS } =
    await import(pathToFileURL(calibratorPath).href);

  const failures = [];
  const warnings = [];
  const metrics = [];
  const abEscalations = [];

  const baseline = loadBaseline(opts.polypurs, opts.baseline);
  const { work, entryModule, isUnified } = prepareWorkspace(opts.polypurs, opts.libRoot);
  const probeCacheDir = path.join(work, 'probe-cache');
  fs.mkdirSync(probeCacheDir, { recursive: true });

  try {
    const initialProbe = runUniversalProbe({ rounds: 1, cacheDir: probeCacheDir });
    const cal = calibrateRunner(initialProbe);
    console.log(
      `Universal probe (${initialProbe.kind}): cpu=${initialProbe.cpu_ms.toFixed(1)} ms, mem=${initialProbe.mem_ms.toFixed(1)} ms, composite=${initialProbe.composite_ms.toFixed(1)} ms`,
    );
    console.log(
      `Runner scales (vs M4 Pro): total=${cal.scale.toFixed(2)}x (PHP=${cal.phpScale.toFixed(2)}x, probe_comp=${cal.univCompositeScale.toFixed(2)}x), case=${cal.caseScale.toFixed(2)}x (probe_mem=${cal.univMemScale.toFixed(2)}x)`,
    );

    const compileInterleaved = (label, outDirName, extraArgs) =>
      measureInterleaved(
        () => {
          const outDir = path.join(work, outDirName);
          fs.rmSync(outDir, { recursive: true, force: true });
          const { parsed, wallMs } = runCompiler(opts.bin, work, entryModule, label, [
            ...extraArgs,
            '--output',
            outDirName,
          ]);
          const codeSizeBytes = dirSizeBytes(outDir, ['.php']);
          return {
            elapsedMs: parsed.backendTotalMs ?? wallMs,
            payload: { parsed, wallMs, codeSizeBytes },
          };
        },
        { profile: 'composite', rounds: 1, warmup: 0, cacheDir: probeCacheDir },
      );

    const relMeasure = compileInterleaved('Release', 'output', ['--profile-build']);
    const { parsed: rel, wallMs: relWallMs, codeSizeBytes: releaseBytes } = relMeasure.payload;
    console.log(
      `Compile Release (${entryModule}, ${rel.modulesTotal} mods): backend=${rel.backendTotalMs} ms (mu=${rel.frontendMs} ms, opt+emit=${rel.optEmitMs} ms, wall=${Math.round(relWallMs)} ms, norm=${relMeasure.normMedianRatio.toFixed(2)}x, size=${(releaseBytes / 1024).toFixed(1)} KiB)`,
    );

    const devMeasure = compileInterleaved('--dev', 'output-dev', ['--dev', '--profile-build']);
    const { parsed: dev, wallMs: devWallMs, codeSizeBytes: devBytes } = devMeasure.payload;
    console.log(
      `Compile --dev   (${entryModule}, ${dev.modulesTotal} mods): backend=${dev.backendTotalMs} ms (mu=${dev.frontendMs} ms, opt+emit=${dev.optEmitMs} ms, wall=${Math.round(devWallMs)} ms, norm=${devMeasure.normMedianRatio.toFixed(2)}x, size=${(devBytes / 1024).toFixed(1)} KiB)`,
    );

    const codeSize = { releaseBytes, devBytes };
    const { slowestModules, alerts: compileFallbackAlerts } = checkCompileGuardrails(
      rel,
      dev,
      opts,
      failures,
      warnings,
      entryModule,
    );

    const sentinels = checkCodegenSentinels(path.join(work, 'output'), entryModule);
    for (const s of sentinels) {
      console.log(`  [${s.ok ? 'PASS' : 'FAIL'}] ${s.name}: ${s.detail}`);
      if (!s.ok) failures.push(`Layer 1 sentinel: ${s.name} (${s.detail})`);
    }

    const rtMeasure = measureInterleaved(
      () => {
        const res = runAndValidateBenchmarks(work, opts.polypurs, entryModule, isUnified, 'output');
        return { elapsedMs: res.timings.allActualMs, payload: res };
      },
      { profile: 'composite', rounds: opts.rounds, warmup: 0, cacheDir: probeCacheDir },
    );
    const { validated } = rtMeasure.payload;
    console.log(
      `Universal runtime ratio (${entryModule}): raw=${rtMeasure.rawMedianMs.toFixed(2)} ms, probe_mid=${rtMeasure.probeMedianMs.toFixed(2)} ms, norm=${rtMeasure.normMedianRatio.toFixed(4)}x, drift=${(rtMeasure.maxProbeDrift * 100).toFixed(1)}%`,
    );

    const {
      runtime,
      caps,
      legacyAlert: runtimeFallbackAlert,
    } = evaluateRuntimeGuardrails(
      validated,
      baseline,
      cal,
      opts,
      rtMeasure.probeMedianMs,
      failures,
      warnings,
    );

    // Unified Layer-1 code-size + Layer-2 Pass-1 normalized ratio evaluation + Pass-2 ABBA escalation.
    const calBase = baseline.calibrated;
    const applyVerdict = (ev) => {
      metrics.push(ev);
      if (ev.status === 'fail') failures.push(`${ev.name}: ${ev.reason}`);
      else if (ev.status === 'warn') warnings.push(`${ev.name}: ${ev.reason}`);
    };

    const runCompileAB = (name, label, extraArgs) => {
      console.log(
        `Escalating ${name} to Pass-2 paired interleaved ABBA (${DEFAULT_THRESHOLDS.ab_pairs} pairs)...`,
      );
      const ab = runPairedAB(
        () => {
          fs.rmSync(path.join(work, 'ab-base-out'), { recursive: true, force: true });
          const r = runCompiler(
            opts.baseCompiler,
            work,
            entryModule,
            `${label}-base`,
            [...extraArgs, '--output', 'ab-base-out'],
            { noCache: true },
          );
          return { elapsedMs: r.parsed.backendTotalMs ?? r.wallMs, payload: null };
        },
        () => {
          fs.rmSync(path.join(work, 'ab-head-out'), { recursive: true, force: true });
          const r = runCompiler(
            opts.bin,
            work,
            entryModule,
            `${label}-head`,
            [...extraArgs, '--output', 'ab-head-out'],
            { noCache: true },
          );
          return { elapsedMs: r.parsed.backendTotalMs ?? r.wallMs, payload: null };
        },
        { pairs: DEFAULT_THRESHOLDS.ab_pairs, warmupPairs: DEFAULT_THRESHOLDS.ab_warmup_pairs },
      );
      const { basePayload: _b, headPayload: _h, ...cleanAb } = ab;
      abEscalations.push({ name, ...cleanAb });
      return cleanAb;
    };

    const runRuntimeAB = (name) => {
      console.log(
        `Escalating ${name} to Pass-2 paired interleaved ABBA (${DEFAULT_THRESHOLDS.ab_pairs} pairs)...`,
      );
      fs.rmSync(path.join(work, 'output-base'), { recursive: true, force: true });
      runCompiler(
        opts.baseCompiler,
        work,
        entryModule,
        'Release-base',
        ['--output', 'output-base'],
        { noCache: true },
      );
      const ab = runPairedAB(
        () => {
          const r = runAndValidateBenchmarks(
            work,
            opts.polypurs,
            entryModule,
            isUnified,
            'output-base',
          );
          return { elapsedMs: r.timings.allActualMs, payload: null };
        },
        () => {
          const r = runAndValidateBenchmarks(work, opts.polypurs, entryModule, isUnified, 'output');
          return { elapsedMs: r.timings.allActualMs, payload: null };
        },
        { pairs: DEFAULT_THRESHOLDS.ab_pairs, warmupPairs: DEFAULT_THRESHOLDS.ab_warmup_pairs },
      );
      const { basePayload: _b, headPayload: _h, ...cleanAb } = ab;
      abEscalations.push({ name, ...cleanAb });
      return cleanAb;
    };

    if (calBase) {
      applyVerdict(
        evaluateMetric({
          name: 'compile:release:code_size',
          kind: 'code_size',
          currentValue: releaseBytes,
          baselineValue: calBase.codeSizeReleaseBytes,
        }),
      );
      applyVerdict(
        evaluateMetric({
          name: 'compile:dev:code_size',
          kind: 'code_size',
          currentValue: devBytes,
          baselineValue: calBase.codeSizeDevBytes,
        }),
      );

      let relEv = evaluateMetric({
        name: 'compile:release',
        kind: 'compile',
        currentValue: relMeasure.normMedianRatio,
        baselineValue: calBase.compileReleaseNorm,
        rawDelta:
          calBase.compileReleaseMs != null
            ? relMeasure.rawMedianMs - calBase.compileReleaseMs
            : null,
      });
      if (relEv.needsAb && opts.baseCompiler) {
        const ab = runCompileAB('compile:release', 'Release', ['--profile-build']);
        relEv = evaluateMetric({
          name: 'compile:release',
          kind: 'compile',
          currentValue: relMeasure.normMedianRatio,
          baselineValue: calBase.compileReleaseNorm,
          abResult: ab,
        });
      }
      applyVerdict(relEv);

      let devEv = evaluateMetric({
        name: 'compile:dev',
        kind: 'compile',
        currentValue: devMeasure.normMedianRatio,
        baselineValue: calBase.compileDevNorm,
        rawDelta:
          calBase.compileDevMs != null ? devMeasure.rawMedianMs - calBase.compileDevMs : null,
      });
      if (devEv.needsAb && opts.baseCompiler) {
        const ab = runCompileAB('compile:dev', '--dev', ['--dev', '--profile-build']);
        devEv = evaluateMetric({
          name: 'compile:dev',
          kind: 'compile',
          currentValue: devMeasure.normMedianRatio,
          baselineValue: calBase.compileDevNorm,
          abResult: ab,
        });
      }
      applyVerdict(devEv);

      let rtEv = evaluateMetric({
        name: 'runtime:app-wip',
        kind: 'runtime',
        currentValue: rtMeasure.normMedianRatio,
        baselineValue: calBase.runtimeAllNorm,
        rawDelta:
          calBase.runtimeAllMs != null ? rtMeasure.rawMedianMs - calBase.runtimeAllMs : null,
      });
      if (rtEv.needsAb && opts.baseCompiler) {
        const ab = runRuntimeAB('runtime:app-wip');
        rtEv = evaluateMetric({
          name: 'runtime:app-wip',
          kind: 'runtime',
          currentValue: rtMeasure.normMedianRatio,
          baselineValue: calBase.runtimeAllNorm,
          abResult: ab,
        });
      }
      applyVerdict(rtEv);
    } else if (opts.baseCompiler) {
      // Legacy baseline fallback: only escalate to paired ABBA if a fallback alert fired.
      if (compileFallbackAlerts.release) {
        const ab = runCompileAB('compile:release', 'Release', ['--profile-build']);
        applyVerdict(
          evaluateMetric({
            name: 'compile:release',
            kind: 'compile',
            currentValue: relMeasure.normMedianRatio,
            baselineValue: relMeasure.normMedianRatio,
            abResult: ab,
          }),
        );
      }
      if (compileFallbackAlerts.dev) {
        const ab = runCompileAB('compile:dev', '--dev', ['--dev', '--profile-build']);
        applyVerdict(
          evaluateMetric({
            name: 'compile:dev',
            kind: 'compile',
            currentValue: devMeasure.normMedianRatio,
            baselineValue: devMeasure.normMedianRatio,
            abResult: ab,
          }),
        );
      }
      if (runtimeFallbackAlert) {
        const ab = runRuntimeAB('runtime:app-wip');
        applyVerdict(
          evaluateMetric({
            name: 'runtime:app-wip',
            kind: 'runtime',
            currentValue: rtMeasure.normMedianRatio,
            baselineValue: rtMeasure.normMedianRatio,
            abResult: ab,
          }),
        );
      }
    }

    const incremental = runIncrementalChecks(opts.bin, work, entryModule, opts);
    for (const sc of incremental.scenarios) {
      if (sc.skipped) continue;
      console.log(
        `Incremental ${sc.name} (${sc.mode}): [${sc.ok ? 'PASS' : 'FAIL'}] mu=${sc.muCompiled}/${sc.muTotal} compiled, cache=${sc.cacheHits} hits/${sc.cacheMisses} misses/${sc.cacheStores} stores, opt=${sc.optimizedModules ?? 'n/a'}, wall=${sc.wallMs != null ? Math.round(sc.wallMs) : 'n/a'} ms (cap ${sc.capMs} ms)`,
      );
    }
    for (const f of incremental.failures) {
      failures.push(f);
    }

    const universal = {
      initialProbe,
      compileRelease: stripPayload(relMeasure),
      compileDev: stripPayload(devMeasure),
      runtimeAppWip: stripPayload(rtMeasure),
    };

    if (opts.writeBaseline) {
      const snapshot = {
        schema: 1,
        entryModule,
        calibrated: {
          probeKind: initialProbe.kind,
          codeSizeReleaseBytes: releaseBytes,
          codeSizeDevBytes: devBytes,
          compileReleaseMs: relMeasure.rawMedianMs,
          compileReleaseNorm: relMeasure.normMedianRatio,
          compileDevMs: devMeasure.rawMedianMs,
          compileDevNorm: devMeasure.normMedianRatio,
          runtimeAllMs: rtMeasure.rawMedianMs,
          runtimeAllNorm: rtMeasure.normMedianRatio,
          runtimeStable103Ms: runtime.stable103Ms,
          runtimeStable103Norm: runtime.stable103NormRatio,
        },
      };
      fs.writeFileSync(opts.writeBaseline, `${JSON.stringify(snapshot, null, 2)}\n`);
      console.log(`Wrote calibrated baseline snapshot to ${opts.writeBaseline}`);
    }

    const summaryMd = formatSummaryMarkdown({
      opts,
      cal,
      universal,
      codeSize,
      rel,
      relWallMs,
      dev,
      devWallMs,
      baseline,
      runtime,
      caps,
      metrics,
      abEscalations,
      slowestModules,
      incremental,
      failures,
      warnings,
      entryModule,
    });
    if (opts.summaryFile) fs.appendFileSync(opts.summaryFile, `${summaryMd}\n`);
    if (opts.jsonOut) {
      const payload = {
        ok: failures.length === 0,
        thresholds: DEFAULT_THRESHOLDS,
        universalCalibration: universal,
        calibration: cal,
        codeSize,
        compile: { release: rel, dev, slowestModules: slowestModules.slice(0, 10) },
        sentinels,
        runtime,
        metrics,
        abEscalations,
        incremental,
        failures,
        warnings,
      };
      fs.writeFileSync(opts.jsonOut, `${JSON.stringify(payload, null, 2)}\n`);
    }

    if (failures.length > 0) {
      console.error('\nBENCHMARK GUARD FAILED:');
      for (const f of failures) console.error(`  - ${f}`);
      process.exit(1);
    }
    console.log(
      '\nPASS: all Layer 1 deterministic invariants and Layer 2 universal compile/runtime guardrails passed.',
    );
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
};

await main();
