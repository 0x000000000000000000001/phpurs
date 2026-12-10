#!/usr/bin/env node
// Two-layer CI benchmark & compile-time guardrail powered by pinned altbak.pub.
//
// Layer 1 (deterministic, zero timing noise, blocking):
//   - Zero-purs compilation of altbak.pub full suite (AppWip, or legacy AppAll; 143 benchmarks) in Release and --dev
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
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  LIBRARY_DEPS,
  M4_PRO_CAL_MS,
  PHP_JIT_FLAGS,
  canonicalLabel,
  checkCodegenSentinels,
  checkCompileGuardrails,
  formatSummaryMarkdown,
  loadBaseline,
  parseArgs,
  parseCompileOutput,
  runCmd,
} from './bench-guard-config.mjs';

const rootDir = fileURLToPath(new URL('../..', import.meta.url));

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
  const isUnified = fs.existsSync(path.join(altbakDir, 'bin/benchmark/cases.json'));
  const hasLegacyAppAll = fs.existsSync(path.join(altbakDir, 'src/AppAll.purs'));
  if (!isUnified && !hasLegacyAppAll) {
    throw new Error(
      `Invalid --altbak checkout (missing bin/benchmark/cases.json and src/AppAll.purs): ${altbakDir}`,
    );
  }
  const entryModule = isUnified ? 'AppWip' : 'AppAll';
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

  if (isUnified) {
    const genScript = `
import pathlib, sys
sys.path.insert(0, ${JSON.stringify(path.join(altbakDir, 'bin/benchmark'))})
from status_suite import generate_suite_module, suite_plan
plan = suite_plan('php', include_wip=True, mode='pure')
pathlib.Path(${JSON.stringify(path.join(srcOut, 'AppWip.purs'))}).write_text(
    generate_suite_module(plan['cases'], module_name='AppWip', mode='pure')
)
`;
    const genRes = runCmd('python3', ['-B', '-c', genScript], { cwd: altbakDir, timeout: 30000 });
    if (genRes.status !== 0) {
      throw new Error(`Failed to generate AppWip.purs:\n${genRes.stderr || genRes.stdout}`);
    }
  }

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
  const cachedDir = ['pure-wip-included', 'pure-stable']
    .map((name) => path.join(altbakDir, 'run/bak/php/modes', name))
    .find(
      (dir) =>
        fs.existsSync(path.join(dir, '.spago')) && fs.existsSync(path.join(dir, 'spago.lock')),
    );
  if (cachedDir) {
    fs.symlinkSync(path.join(cachedDir, '.spago'), path.join(work, '.spago'));
    fs.copyFileSync(path.join(cachedDir, 'spago.lock'), path.join(work, 'spago.lock'));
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
  return { work, entryModule, isUnified };
};

const evaluateRuntimeGuardrails = (validated, baseline, cal, opts, failures) => {
  const sum = (xs) => xs.reduce((a, b) => a + b, 0);
  const rawLabels = validated.library
    ? [...validated.labels, ...validated.library.labels]
    : [...validated.labels];
  const allLabels = rawLabels.map(canonicalLabel);
  const allTimesUs = validated.library
    ? [...validated.times_us, ...validated.library.times_us]
    : [...validated.times_us];
  const actualMap = new Map(allLabels.map((label, i) => [label, allTimesUs[i]]));
  const missingActual = baseline.allLabels.filter((l) => !Number.isFinite(actualMap.get(l)));
  if (missingActual.length > 0) {
    failures.push(
      `Layer 1 runtime: missing ${missingActual.length} benchmark timing(s) (${missingActual.slice(0, 5).join(', ')})`,
    );
  }
  const missingBase = allLabels.filter((l) => !Number.isFinite(baseline.caseMap.get(l)));
  if (missingBase.length > 0) {
    failures.push(
      `Layer 1 baseline: missing ${missingBase.length} baseline timing(s) (${missingBase.slice(0, 5).join(', ')})`,
    );
  }
  const coreMs = sum(baseline.coreLabels.map((l) => actualMap.get(l))) / 1000;
  const stableLibMs = sum(baseline.stableLibLabels.map((l) => actualMap.get(l))) / 1000;
  const wip40Ms = sum(baseline.wipLibLabels.map((l) => actualMap.get(l))) / 1000;
  const stable103Ms = coreMs + stableLibMs;
  const all143Ms = stable103Ms + wip40Ms;

  const stable103CapMs = Math.max(
    450,
    baseline.stable103TotalMs * cal.scale * opts.totalMultiplier,
  );
  const all143CapMs = Math.max(1500, baseline.all143TotalMs * cal.scale * opts.totalMultiplier);

  console.log(
    `Runtime (143/143 oracles PASS): core=${coreMs.toFixed(2)} ms | stable103=${stable103Ms.toFixed(2)} ms (cap ${stable103CapMs.toFixed(0)} ms) | all143=${all143Ms.toFixed(2)} ms (cap ${all143CapMs.toFixed(0)} ms)`,
  );

  if (!Number.isFinite(stable103Ms) || stable103Ms > stable103CapMs) {
    failures.push(
      `Layer 2 runtime: 103 stable total ${stable103Ms.toFixed(2)} ms > ${stable103CapMs.toFixed(0)} ms cap (calibrated baseline ${(baseline.stable103TotalMs * cal.scale).toFixed(1)} ms)`,
    );
  }
  if (!Number.isFinite(all143Ms) || all143Ms > all143CapMs) {
    failures.push(
      `Layer 2 runtime: 143 total ${all143Ms.toFixed(2)} ms > ${all143CapMs.toFixed(0)} ms cap (calibrated baseline ${(baseline.all143TotalMs * cal.scale).toFixed(1)} ms)`,
    );
  }

  const rows = allLabels.map((label, i) => ({
    label,
    actualUs: allTimesUs[i],
    baseUs: baseline.caseMap.get(label),
  }));

  for (const r of rows) {
    const calBase = r.baseUs * cal.scale;
    r.ratio = r.actualUs / calBase;
    if (
      r.baseUs >= opts.caseMinBaselineUs &&
      r.actualUs > calBase * opts.caseMultiplier &&
      r.actualUs - calBase > opts.caseMinDeltaUs
    ) {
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

  return {
    runtime: { coreMs, stable103Ms, wip40Ms, all143Ms, topSlowest, topRatios },
    caps: { stable103CapMs, all143CapMs },
  };
};

const runAndValidateBenchmarks = (work, altbakDir, entryModule, isUnified) => {
  const opcacheDir = path.join(work, 'opcache');
  fs.mkdirSync(opcacheDir, { recursive: true });
  const execRes = runCmd(
    'php',
    [
      ...PHP_JIT_FLAGS,
      '-d',
      `opcache.file_cache=${opcacheDir}`,
      path.join(work, `output/${entryModule}/main.mod.php`),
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
sys.path.insert(0, ${JSON.stringify(path.join(altbakDir, 'bin/benchmark'))})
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
  return JSON.parse(valRes.stdout);
};

const main = () => {
  const opts = parseArgs(process.argv.slice(2), rootDir);
  if (!fs.existsSync(opts.bin)) throw new Error(`Missing phpurs binary: ${opts.bin}`);
  if (
    !fs.existsSync(path.join(opts.altbak, 'bin/benchmark/cases.json')) &&
    !fs.existsSync(path.join(opts.altbak, 'src/AppAll.purs'))
  ) {
    throw new Error(`Invalid --altbak checkout: ${opts.altbak}`);
  }

  const failures = [];
  const warnings = [];
  const cal = calibrateRunner();
  console.log(
    `Runner calibration: ${cal.calMs.toFixed(1)} ms (M4 Pro ref ${M4_PRO_CAL_MS} ms, scale=${cal.scale.toFixed(2)}x)`,
  );

  const baseline = loadBaseline(opts.altbak);
  const { work, entryModule, isUnified } = prepareWorkspace(opts.altbak, opts.libRoot);

  try {
    const isJsBin = opts.bin.endsWith('.js');
    const compileMode = (label, extraArgs) => {
      const fullArgs = ['--spago', '--no-cache', '--main', entryModule, ...extraArgs];
      const res = runCmd(
        isJsBin ? process.execPath : opts.bin,
        isJsBin ? [opts.bin, ...fullArgs] : fullArgs,
        { cwd: work, timeout: 180000 },
      );
      if (res.status !== 0) {
        throw new Error(
          `${entryModule} ${label} compile failed (${res.status}):\n${res.stderr.slice(-2000)}`,
        );
      }
      const parsed = parseCompileOutput(`${res.stderr}\n${res.stdout}`);
      console.log(
        `Compile ${label.padEnd(7)} (${entryModule}, ${parsed.modulesTotal} mods): backend=${parsed.backendTotalMs} ms (mu=${parsed.frontendMs} ms, opt+emit=${parsed.optEmitMs} ms, wall=${Math.round(res.wallMs)} ms)`,
      );
      return { parsed, wallMs: res.wallMs };
    };

    const { parsed: rel, wallMs: relWallMs } = compileMode('Release', [
      '--profile-build',
      '--output',
      'output',
    ]);
    const { parsed: dev, wallMs: devWallMs } = compileMode('--dev', [
      '--dev',
      '--profile-build',
      '--output',
      'output-dev',
    ]);

    const slowestModules = checkCompileGuardrails(rel, dev, opts, failures, warnings, entryModule);
    const sentinels = checkCodegenSentinels(path.join(work, 'output'), entryModule);
    for (const s of sentinels) {
      console.log(`  [${s.ok ? 'PASS' : 'FAIL'}] ${s.name}: ${s.detail}`);
      if (!s.ok) failures.push(`Layer 1 sentinel: ${s.name} (${s.detail})`);
    }

    const validated = runAndValidateBenchmarks(work, opts.altbak, entryModule, isUnified);
    const { runtime, caps } = evaluateRuntimeGuardrails(validated, baseline, cal, opts, failures);

    const summaryMd = formatSummaryMarkdown({
      opts,
      cal,
      rel,
      relWallMs,
      dev,
      devWallMs,
      baseline,
      runtime,
      caps,
      slowestModules,
      failures,
      warnings,
      entryModule,
    });
    if (opts.summaryFile) fs.appendFileSync(opts.summaryFile, `${summaryMd}\n`);
    if (opts.jsonOut) {
      const payload = {
        ok: failures.length === 0,
        calibration: cal,
        compile: { release: rel, dev, slowestModules: slowestModules.slice(0, 10) },
        sentinels,
        runtime,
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
      '\nPASS: all Layer 1 deterministic invariants and Layer 2 compile/runtime guardrails passed.',
    );
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
};

main();
