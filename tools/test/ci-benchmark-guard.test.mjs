import assert from 'node:assert/strict';
import test from 'node:test';
import {
  DEFAULT_INCREMENTAL_CAPS,
  evaluateIncrementalChecks,
  formatSummaryMarkdown,
  parseCompileOutput,
} from './bench-guard-config.mjs';

const makeWarmNoopSample = (overrides = {}) => ({
  parsed: {
    backendTotalMs: 240,
    frontendMs: 90,
    optEmitMs: 120,
    modulesTotal: 250,
    muCompiled: 0,
    muCached: 250,
    muTotal: 250,
    cacheHits: 250,
    cacheMisses: 0,
    cacheStores: 0,
    rewriteWarnings: 0,
    profile: {
      status: 'completed',
      modules: [
        { name: 'Prelude', source: 'cache' },
        { name: 'AppWip', source: 'cache' },
      ],
    },
    ...(overrides.parsed || {}),
  },
  wallMs: overrides.wallMs ?? 350,
});

const makeEntrySample = (overrides = {}) => ({
  parsed: {
    backendTotalMs: 480,
    frontendMs: 180,
    optEmitMs: 260,
    modulesTotal: 250,
    muCompiled: 1,
    muCached: 249,
    muTotal: 250,
    cacheHits: 249,
    cacheMisses: 1,
    cacheStores: 1,
    rewriteWarnings: 0,
    profile: {
      status: 'completed',
      modules: [
        { name: 'Prelude', source: 'cache' },
        { name: 'AppWip', source: 'optimized' },
      ],
    },
    ...(overrides.parsed || {}),
  },
  wallMs: overrides.wallMs ?? 600,
});

const makeSharedSample = (overrides = {}) => ({
  parsed: {
    backendTotalMs: 820,
    frontendMs: 220,
    optEmitMs: 560,
    modulesTotal: 250,
    muCompiled: 1,
    muCached: 249,
    muTotal: 250,
    cacheHits: 248,
    cacheMisses: 2,
    cacheStores: 2,
    rewriteWarnings: 0,
    profile: { status: 'completed', modules: [] },
    ...(overrides.parsed || {}),
  },
  wallMs: overrides.wallMs ?? 950,
});

const makeDevWarmNoopSample = (overrides = {}) => ({
  parsed: {
    backendTotalMs: 180,
    frontendMs: 80,
    optEmitMs: 80,
    modulesTotal: 250,
    muCompiled: 0,
    muCached: 250,
    muTotal: 250,
    cacheHits: 250,
    cacheMisses: 0,
    cacheStores: 0,
    rewriteWarnings: 0,
    profile: { status: 'completed', modules: [] },
    ...(overrides.parsed || {}),
  },
  wallMs: overrides.wallMs ?? 250,
});

test('parseCompileOutput extracts mu and cache counters while preserving existing fields', () => {
  const raw = [
    '[phpurs] mu: 1 compiled, 249 cached (250 total) [in-memory]',
    '[phpurs] mu frontend: 145 ms',
    '[phpurs] optimize + emit: 312 ms',
    '[phpurs] cache: 249 hits, 1 misses, 1 stores',
    '[phpurs] backend total: 498 ms',
    '[phpurs] build-profile: {"status":"completed","modules":[{"name":"AppWip","source":"optimized"}]}',
  ].join('\n');

  const parsed = parseCompileOutput(raw);
  assert.equal(parsed.backendTotalMs, 498);
  assert.equal(parsed.frontendMs, 145);
  assert.equal(parsed.optEmitMs, 312);
  assert.equal(parsed.modulesTotal, 250);
  assert.equal(parsed.muCompiled, 1);
  assert.equal(parsed.muCached, 249);
  assert.equal(parsed.muTotal, 250);
  assert.equal(parsed.cacheHits, 249);
  assert.equal(parsed.cacheMisses, 1);
  assert.equal(parsed.cacheStores, 1);
  assert.equal(parsed.rewriteWarnings, 0);
  assert.deepEqual(parsed.profile, {
    status: 'completed',
    modules: [{ name: 'AppWip', source: 'optimized' }],
  });
});

test('parseCompileOutput returns null counters when cache or mu lines are absent', () => {
  const raw = ['[phpurs] backend total: 1200 ms', 'warning: rewrite limit reached in Foo'].join(
    '\n',
  );

  const parsed = parseCompileOutput(raw);
  assert.equal(parsed.backendTotalMs, 1200);
  assert.equal(parsed.frontendMs, null);
  assert.equal(parsed.optEmitMs, null);
  assert.equal(parsed.modulesTotal, null);
  assert.equal(parsed.muCompiled, null);
  assert.equal(parsed.muCached, null);
  assert.equal(parsed.muTotal, null);
  assert.equal(parsed.cacheHits, null);
  assert.equal(parsed.cacheMisses, null);
  assert.equal(parsed.cacheStores, null);
  assert.equal(parsed.profile, null);
  assert.equal(parsed.rewriteWarnings, 1);
});

test('evaluateIncrementalChecks passes when all Layer 1 invariants and Layer 2 caps hold', () => {
  const res = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample(),
    entryLiteral: makeEntrySample(),
    entryStructural: makeEntrySample(),
    sharedUtility: makeSharedSample({ parsed: { cacheMisses: 3, cacheHits: 247 } }),
    devWarmNoop: makeDevWarmNoopSample(),
  });

  assert.equal(res.ok, true);
  assert.deepEqual(res.failures, []);
  assert.deepEqual(res.caps, DEFAULT_INCREMENTAL_CAPS);
  assert.equal(res.scenarios.length, 5);
  assert.equal(res.checks.warmNoop.optimizedModules, 0);
  assert.equal(res.checks.devWarmNoop.skipped, false);
});

test('evaluateIncrementalChecks accepts flat samples and skips devWarmNoop when omitted', () => {
  const res = evaluateIncrementalChecks({
    warmNoop: {
      muCompiled: 0,
      muCached: 210,
      muTotal: 210,
      cacheHits: 210,
      cacheMisses: 0,
      cacheStores: 0,
      wallMs: 300,
    },
    entryLiteral: {
      muCompiled: 1,
      muCached: 209,
      muTotal: 210,
      cacheHits: 209,
      cacheMisses: 1,
      cacheStores: 1,
      wallMs: 500,
    },
    entryStructural: {
      muCompiled: 1,
      muCached: 209,
      muTotal: 210,
      cacheHits: 209,
      cacheMisses: 1,
      cacheStores: 1,
      wallMs: 520,
    },
    sharedUtility: {
      muCompiled: 1,
      muCached: 209,
      muTotal: 210,
      cacheHits: 209,
      cacheMisses: 1,
      cacheStores: 1,
      wallMs: 700,
    },
  });

  assert.equal(res.ok, true);
  assert.deepEqual(res.failures, []);
  assert.equal(res.checks.devWarmNoop.skipped, true);
  assert.equal(res.checks.devWarmNoop.ok, true);
});

test('evaluateIncrementalChecks catches warmNoop regressions including optimized modules', () => {
  const res = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample({
      parsed: {
        muCompiled: 1,
        muCached: 249,
        cacheMisses: 1,
        cacheStores: 1,
        profile: {
          status: 'completed',
          modules: [
            { name: 'Prelude', source: 'cache' },
            { name: 'AppWip', source: 'optimized' },
          ],
        },
      },
    }),
    entryLiteral: makeEntrySample(),
    entryStructural: makeEntrySample(),
    sharedUtility: makeSharedSample(),
    devWarmNoop: makeDevWarmNoopSample(),
  });

  assert.equal(res.ok, false);
  assert.equal(res.checks.warmNoop.ok, false);
  assert.equal(res.checks.warmNoop.optimizedModules, 1);
  assert.ok(res.failures.some((f) => f.includes('warmNoop') && f.includes('muCompiled')));
  assert.ok(res.failures.some((f) => f.includes('warmNoop') && f.includes('muCached')));
  assert.ok(res.failures.some((f) => f.includes('warmNoop') && f.includes('cacheMisses')));
  assert.ok(res.failures.some((f) => f.includes('warmNoop') && f.includes('cacheStores')));
  assert.ok(res.failures.some((f) => f.includes('warmNoop') && f.includes('optimized modules')));
});

test('evaluateIncrementalChecks catches entryLiteral, entryStructural, sharedUtility, and devWarmNoop violations', () => {
  const res = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample(),
    entryLiteral: makeEntrySample({
      parsed: { muCompiled: 2, cacheMisses: 2, cacheHits: 248 },
    }),
    entryStructural: makeEntrySample({
      parsed: { muCompiled: 1, cacheMisses: 1, cacheHits: 240 },
    }),
    sharedUtility: makeSharedSample({
      parsed: { muCompiled: 1, cacheMisses: 4, cacheHits: 246 },
    }),
    devWarmNoop: makeDevWarmNoopSample({
      parsed: { muCompiled: 1, cacheMisses: 1 },
    }),
  });

  assert.equal(res.ok, false);
  assert.equal(res.checks.entryLiteral.ok, false);
  assert.equal(res.checks.entryStructural.ok, false);
  assert.equal(res.checks.sharedUtility.ok, false);
  assert.equal(res.checks.devWarmNoop.ok, false);
  assert.ok(res.failures.some((f) => f.includes('entryLiteral') && f.includes('muCompiled')));
  assert.ok(res.failures.some((f) => f.includes('entryStructural') && f.includes('cacheHits')));
  assert.ok(res.failures.some((f) => f.includes('sharedUtility') && f.includes('cacheMisses')));
  assert.ok(res.failures.some((f) => f.includes('devWarmNoop') && f.includes('cacheMisses')));
});

test('evaluateIncrementalChecks rejects missing cache telemetry (e.g. accidental --no-cache)', () => {
  const res = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample({
      parsed: { cacheHits: null, cacheMisses: null, cacheStores: null },
    }),
    entryLiteral: makeEntrySample({
      parsed: { cacheHits: null, cacheMisses: null, cacheStores: null },
    }),
    entryStructural: makeEntrySample(),
    sharedUtility: makeSharedSample({
      parsed: { cacheHits: null, cacheMisses: null, cacheStores: null },
    }),
    devWarmNoop: makeDevWarmNoopSample({
      parsed: { cacheHits: null, cacheMisses: null, cacheStores: null },
    }),
  });

  assert.equal(res.ok, false);
  assert.equal(res.checks.warmNoop.ok, false);
  assert.equal(res.checks.entryLiteral.ok, false);
  assert.equal(res.checks.sharedUtility.ok, false);
  assert.equal(res.checks.devWarmNoop.ok, false);
});

test('evaluateIncrementalChecks uses Purlog-pruned activeTotal from warmNoop when smaller than muTotal', () => {
  const passRes = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample({
      parsed: { muTotal: 250, muCached: 250, cacheHits: 212, cacheMisses: 0, cacheStores: 0 },
    }),
    entryLiteral: makeEntrySample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 211, cacheMisses: 1 },
    }),
    entryStructural: makeEntrySample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 211, cacheMisses: 1 },
    }),
    sharedUtility: makeSharedSample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 210, cacheMisses: 2 },
    }),
    devWarmNoop: makeDevWarmNoopSample(),
  });

  assert.equal(passRes.ok, true);
  assert.deepEqual(passRes.failures, []);

  const failRes = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample({
      parsed: { muTotal: 250, muCached: 250, cacheHits: 212, cacheMisses: 0, cacheStores: 0 },
    }),
    entryLiteral: makeEntrySample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 205, cacheMisses: 1 },
    }),
    entryStructural: makeEntrySample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 211, cacheMisses: 1 },
    }),
    sharedUtility: makeSharedSample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 210, cacheMisses: 2 },
    }),
  });

  assert.equal(failRes.ok, false);
  assert.equal(failRes.checks.entryLiteral.ok, false);
  assert.equal(failRes.checks.entryStructural.ok, true);
  assert.ok(failRes.failures.some((f) => f.includes('entryLiteral') && f.includes('211')));

  const fallbackRes = evaluateIncrementalChecks({
    warmNoop: null,
    entryLiteral: makeEntrySample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 249, cacheMisses: 1 },
    }),
    entryStructural: makeEntrySample({
      parsed: { muTotal: 250, muCompiled: 1, cacheHits: 248, cacheMisses: 1 },
    }),
    sharedUtility: makeSharedSample(),
  });

  assert.equal(fallbackRes.checks.warmNoop.ok, false);
  assert.equal(fallbackRes.checks.entryLiteral.ok, true);
  assert.equal(fallbackRes.checks.entryStructural.ok, false);
  assert.ok(fallbackRes.failures.some((f) => f.includes('entryStructural') && f.includes('249')));
});

test('evaluateIncrementalChecks enforces Layer 2 wall-clock anti-explosion caps', () => {
  const res = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample({ wallMs: 10001 }),
    entryLiteral: makeEntrySample({ wallMs: 15001 }),
    entryStructural: makeEntrySample({ wallMs: 14999 }),
    sharedUtility: makeSharedSample({ wallMs: 20001 }),
    devWarmNoop: makeDevWarmNoopSample({ wallMs: 10500 }),
  });

  assert.equal(res.ok, false);
  assert.equal(res.checks.warmNoop.ok, false);
  assert.equal(res.checks.entryLiteral.ok, false);
  assert.equal(res.checks.entryStructural.ok, true);
  assert.equal(res.checks.sharedUtility.ok, false);
  assert.equal(res.checks.devWarmNoop.ok, false);
  assert.equal(res.failures.filter((f) => f.startsWith('Layer 2 incremental')).length, 4);
});

test('formatSummaryMarkdown renders additive incremental section when present and stays compatible when omitted', () => {
  const baseCtx = {
    opts: {
      bin: '/tmp/phpurs-native',
      maxCompileReleaseMs: 90000,
      maxCompileDevMs: 60000,
    },
    cal: {
      scale: 1.0,
      phpScale: 1.0,
      univCompositeScale: 1.0,
      caseScale: 1.0,
      univMemScale: 1.0,
    },
    universal: null,
    codeSize: { releaseBytes: 102400, devBytes: 122880 },
    rel: { modulesTotal: 250, frontendMs: 1000, optEmitMs: 2000, backendTotalMs: 3000 },
    relWallMs: 3100,
    dev: { modulesTotal: 250, frontendMs: 1000, optEmitMs: 500, backendTotalMs: 1500 },
    devWallMs: 1600,
    baseline: {
      allLabels: ['A'],
      wipLibLabels: [],
      coreTotalMs: 10,
      stable103TotalMs: 20,
      wip40TotalMs: 5,
      all143TotalMs: 25,
    },
    runtime: {
      totalCaseCount: 1,
      coreMs: 10,
      stable103Ms: 20,
      stable103NormRatio: null,
      wip40Ms: 5,
      all143Ms: 25,
      allActualMs: 25,
      topRatios: [],
    },
    caps: { stable103CapMs: 500, all143CapMs: 1500 },
    metrics: [],
    abEscalations: [],
    slowestModules: [{ name: 'AppWip', ms: 120 }],
    failures: [],
    warnings: [],
    entryModule: 'AppWip',
  };

  const withoutInc = formatSummaryMarkdown(baseCtx);
  assert.ok(!withoutInc.includes('### Incremental Build & Cache Guardrails'));

  const incremental = evaluateIncrementalChecks({
    warmNoop: makeWarmNoopSample(),
    entryLiteral: makeEntrySample(),
    entryStructural: makeEntrySample(),
    sharedUtility: makeSharedSample(),
    devWarmNoop: makeDevWarmNoopSample(),
  });
  const withInc = formatSummaryMarkdown({ ...baseCtx, incremental });
  assert.ok(withInc.includes('### Incremental Build & Cache Guardrails'));
  assert.ok(withInc.includes('| `warmNoop` | Release |'));
  assert.ok(withInc.includes('| `sharedUtility` | Release |'));
  assert.ok(withInc.includes('| `devWarmNoop` | --dev |'));
});
