// Enforce the maintainability conventions that neither the compiler nor the
// formatters can check. The baseline records accepted debt; anything new fails.
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  budgetExempt,
  declarations,
  emDashLinesOf,
  findBudgetLiterals,
  forbiddenImports,
  functionLimit,
  hasForeignImport,
  importsOf,
  layerRules,
  lineCount,
  moduleLimit,
  moduleNameOf,
  rawSentinelsOf,
} from './conventions-rules.mjs';

const root = fileURLToPath(new URL('../..', import.meta.url));
const srcRoot = path.join(root, 'src');
const baselinePath = path.join(root, 'tools', 'check', 'conventions-baseline.json');
const updateBaseline = process.argv.includes('--update-baseline');

const errors = [];
const warnings = [];

function reportError(file, line, rule, message) {
  errors.push({ file, line, rule, message });
}

function reportWarning(file, line, rule, message) {
  warnings.push({ file, line, rule, message });
}

const ignoredDirs = new Set(['node_modules', '.spago', 'output', 'output-es', 'output-test']);

async function walk(directory, extensions = ['.purs'], skipPaths = new Set()) {
  let entries;
  try {
    entries = await fs.readdir(directory, { withFileTypes: true });
  } catch (error) {
    if (error.code === 'ENOENT') return [];
    throw error;
  }
  const files = [];
  for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
    const full = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      if (ignoredDirs.has(entry.name) || skipPaths.has(full)) continue;
      files.push(...(await walk(full, extensions, skipPaths)));
    } else if (entry.isFile() && extensions.some((ext) => entry.name.endsWith(ext))) {
      files.push(full);
    }
  }
  return files;
}

async function readBaseline() {
  try {
    return JSON.parse(await fs.readFile(baselinePath, 'utf8'));
  } catch (error) {
    if (error.code === 'ENOENT') {
      return { reviewed: '', modules: {}, functions: {}, headers: [], rawSentinel: {} };
    }
    throw error;
  }
}

const relative = (file) => path.relative(root, file).split(path.sep).join('/');
const baseline = await readBaseline();
const files = await walk(srcRoot);

const modules = [];
for (const file of files) {
  const source = await fs.readFile(file, 'utf8');
  const lines = source.split('\n');
  modules.push({
    rel: relative(file),
    source,
    moduleName: moduleNameOf(source),
    size: lineCount(source),
    hasHeader: lines.slice(0, 10).some((line) => line.includes('-- |')),
    declarations: declarations(source),
    imports: importsOf(source),
    sentinels: rawSentinelsOf(lines),
  });
}

const baselineModules = baseline.modules ?? {};
const baselineFunctions = baseline.functions ?? {};
const baselineHeaders = baseline.headers ?? [];
const baselineSentinels = baseline.rawSentinel ?? {};

const acceptedModules = {};
const acceptedFunctions = {};
const acceptedHeaders = [];
const acceptedSentinels = {};

for (const module of modules) {
  if (!budgetExempt.has(module.rel)) {
    for (const hit of findBudgetLiterals(module.source)) {
      reportError(
        module.rel,
        hit.line,
        'budget-literal',
        `numeric threshold ${hit.literal} outside Phpurs.Budget`,
      );
    }
  }

  if (!module.hasHeader) {
    if (updateBaseline || baselineHeaders.includes(module.rel)) acceptedHeaders.push(module.rel);
    else reportError(module.rel, 1, 'header', 'module needs a `-- |` responsibility header');
  }

  if (module.size > moduleLimit) {
    const allowed = baselineModules[module.rel];
    if (updateBaseline || (typeof allowed === 'number' && module.size <= allowed))
      acceptedModules[module.rel] = module.size;
    else
      reportError(
        module.rel,
        1,
        'module-size',
        `module has ${module.size} lines (limit ${moduleLimit}); split it or record justified debt`,
      );
  }

  for (const declaration of module.declarations) {
    if (declaration.length <= functionLimit) continue;
    const key = `${module.rel}::${declaration.name}`;
    const allowed = baselineFunctions[key];
    if (updateBaseline || (typeof allowed === 'number' && declaration.length <= allowed)) {
      acceptedFunctions[key] = declaration.length;
    } else {
      reportError(
        module.rel,
        declaration.line,
        'function-size',
        `${declaration.name} has ${declaration.length} lines (limit ${functionLimit})`,
      );
    }
  }

  if (module.sentinels.length > 0) {
    const allowed = baselineSentinels[module.rel] ?? 0;
    if (updateBaseline || module.sentinels.length <= allowed) {
      acceptedSentinels[module.rel] = module.sentinels.length;
    } else {
      for (const sentinel of module.sentinels.slice(allowed))
        reportError(
          module.rel,
          sentinel.index + 1,
          'raw-sentinel',
          'empty PhpRaw sentinel; use a typed AST node',
        );
    }
  }

  for (const imported of module.imports) {
    if (!/^(Phpurs|Main)(\.|$)/.test(imported.name)) continue;
    // Pure leaf modules (budgets, SHA-256 hashing) are shared across layers,
    // except core leaf modules themselves must remain dependency-free.
    const isCoreLeaf = /^Phpurs\.(Budget|Hash|RuntimeNames)$/.test(module.moduleName);
    if (!isCoreLeaf && (imported.name === 'Phpurs.Budget' || imported.name === 'Phpurs.Hash')) {
      continue;
    }
    for (const rule of layerRules) {
      if (!rule.layer.test(module.moduleName) || rule.allows(imported.name)) continue;
      reportError(module.rel, imported.line, 'imports', `${rule.message}: ${imported.name}`);
    }
    for (const rule of forbiddenImports) {
      if (!rule.from.test(module.moduleName) || !rule.to.test(imported.name)) continue;
      reportError(module.rel, imported.line, 'imports', `${rule.message}: ${imported.name}`);
    }
  }
}

// Enforce 1-to-1 `.js`/`.go` host FFI companion parity under `src/`.
const srcJsFiles = new Set((await walk(srcRoot, ['.js'])).map(relative));
const srcGoFiles = new Set((await walk(srcRoot, ['.go'])).map(relative));
const foreignPursStems = new Set();
for (const module of modules) {
  if (!hasForeignImport(module.source)) continue;
  const stem = module.rel.slice(0, -'.purs'.length);
  foreignPursStems.add(stem);
  if (!srcJsFiles.has(`${stem}.js`)) {
    reportError(module.rel, 1, 'ffi-parity', `missing JS host companion ${stem}.js`);
  }
  if (!srcGoFiles.has(`${stem}.go`)) {
    reportError(module.rel, 1, 'ffi-parity', `missing Go host companion ${stem}.go`);
  }
}
for (const jsRel of srcJsFiles) {
  const stem = jsRel.slice(0, -'.js'.length);
  if (!foreignPursStems.has(stem)) {
    reportError(
      jsRel,
      1,
      'ffi-parity',
      `orphaned JS companion without foreign import in ${stem}.purs`,
    );
  }
  if (!srcGoFiles.has(`${stem}.go`)) {
    reportError(jsRel, 1, 'ffi-parity', `JS host companion lacks matching Go file ${stem}.go`);
  }
}
for (const goRel of srcGoFiles) {
  const stem = goRel.slice(0, -'.go'.length);
  if (!foreignPursStems.has(stem)) {
    reportError(
      goRel,
      1,
      'ffi-parity',
      `orphaned Go companion without foreign import in ${stem}.purs`,
    );
  }
  if (!srcJsFiles.has(`${stem}.js`)) {
    reportError(goRel, 1, 'ffi-parity', `Go host companion lacks matching JS file ${stem}.js`);
  }
  const goSource = await fs.readFile(path.join(root, goRel), 'utf8');
  goSource.split('\n').forEach((text, index) => {
    if (/\bgopurs_runtime\b/.test(text)) {
      reportError(
        goRel,
        index + 1,
        'go-ffi-leak',
        'do not reference gopurs_runtime in Go FFI; use idiomatic Go signatures and generics',
      );
    }
  });
}

// Forbid wave-numbered filenames under `src/`, `tests/`, and `tools/`, and
// forbid em-dash (U+2014) characters across source, tool, and test scripts.
const testsSkip = new Set([path.join(root, 'tests', 'runner')]);
const toolMjsFiles = await walk(path.join(root, 'tools'), ['.mjs']);
const testMjsFiles = await walk(path.join(root, 'tests'), ['.mjs'], testsSkip);
const namedTargets = [
  ...files,
  ...toolMjsFiles,
  ...testMjsFiles,
  ...(await walk(path.join(root, 'tests'), ['.purs'], testsSkip)),
];
for (const full of namedTargets) {
  const rel = relative(full);
  if (/^wave\d+/i.test(path.basename(full))) {
    reportError(
      rel,
      1,
      'filename',
      'wave-numbered filenames are forbidden; name files after the pass or feature',
    );
  }
}

const emDashTargets = [
  ...modules.map((m) => ({ rel: m.rel, source: m.source })),
  ...(await Promise.all(
    [...(await walk(srcRoot, ['.js', '.go'])), ...toolMjsFiles, ...testMjsFiles].map(
      async (full) => ({ rel: relative(full), source: await fs.readFile(full, 'utf8') }),
    ),
  )),
];
for (const target of emDashTargets) {
  for (const line of emDashLinesOf(target.source)) {
    reportError(
      target.rel,
      line,
      'em-dash',
      'em-dash (U+2014) is forbidden; use standard punctuation',
    );
  }
}

// Flag repaid debt so the baseline ratchets down instead of staying stale.
const modulesByPath = new Map(modules.map((module) => [module.rel, module]));
for (const [rel, allowed] of Object.entries(baselineModules)) {
  const module = modulesByPath.get(rel);
  if (!module)
    reportWarning(rel, 1, 'module-size', 'file no longer exists; remove it from the baseline');
  else if (module.size <= moduleLimit)
    reportWarning(rel, 1, 'module-size', 'module is under the limit; remove it from the baseline');
  else if (module.size < allowed)
    reportWarning(
      rel,
      1,
      'module-size',
      `module shrank from ${allowed} to ${module.size}; update the baseline`,
    );
}

const measuredFunctions = new Map();
for (const module of modules)
  for (const declaration of module.declarations)
    measuredFunctions.set(`${module.rel}::${declaration.name}`, declaration.length);
for (const [key, allowed] of Object.entries(baselineFunctions)) {
  const actual = measuredFunctions.get(key);
  const file = key.split('::')[0];
  if (actual === undefined)
    reportWarning(file, 1, 'function-size', `${key} no longer exists; remove it from the baseline`);
  else if (actual <= functionLimit)
    reportWarning(
      file,
      1,
      'function-size',
      `${key} is under the limit; remove it from the baseline`,
    );
  else if (actual < allowed)
    reportWarning(
      file,
      1,
      'function-size',
      `${key} shrank from ${allowed} to ${actual}; update the baseline`,
    );
}

for (const rel of baselineHeaders) {
  const module = modulesByPath.get(rel);
  if (!module)
    reportWarning(rel, 1, 'header', 'file no longer exists; remove it from the baseline');
  else if (module.hasHeader)
    reportWarning(rel, 1, 'header', 'header added; remove this file from the baseline');
}

for (const [rel, allowed] of Object.entries(baselineSentinels)) {
  const module = modulesByPath.get(rel);
  const actual = module?.sentinels.length ?? 0;
  if (actual === 0)
    reportWarning(rel, 1, 'raw-sentinel', 'sentinels removed; remove this file from the baseline');
  else if (actual < allowed)
    reportWarning(
      rel,
      1,
      'raw-sentinel',
      `sentinels dropped from ${allowed} to ${actual}; update the baseline`,
    );
}

if (updateBaseline) {
  const sortObject = (object) =>
    Object.fromEntries(Object.entries(object).sort(([left], [right]) => left.localeCompare(right)));
  const next = {
    reviewed: new Date().toISOString().slice(0, 10),
    note: 'Accepted maintainability debt. Ratchet down: remove an entry when the file no longer violates the limit.',
    modules: sortObject(acceptedModules),
    functions: sortObject(acceptedFunctions),
    headers: acceptedHeaders.sort(),
    rawSentinel: sortObject(acceptedSentinels),
  };
  await fs.writeFile(baselinePath, `${JSON.stringify(next, null, 2)}\n`);
  console.log(`Baseline written: ${relative(baselinePath)}`);
  console.log(
    `${Object.keys(next.modules).length} modules, ${Object.keys(next.functions).length} functions, ` +
      `${next.headers.length} headers, ${Object.keys(next.rawSentinel).length} sentinel files recorded.`,
  );
  process.exit(0);
}

for (const error of errors)
  console.error(`${error.file}:${error.line}: ${error.rule}: ${error.message}`);
for (const warning of warnings)
  console.warn(`${warning.file}:${warning.line}: ${warning.rule}: ${warning.message}`);

const debt = [
  Object.keys(acceptedModules).length && `${Object.keys(acceptedModules).length} modules`,
  Object.keys(acceptedFunctions).length && `${Object.keys(acceptedFunctions).length} functions`,
  acceptedHeaders.length && `${acceptedHeaders.length} headers`,
  Object.keys(acceptedSentinels).length &&
    `${Object.keys(acceptedSentinels).length} sentinel files`,
].filter(Boolean);

console.log(
  `${modules.length} modules checked: ${errors.length} errors, ${warnings.length} warnings, ` +
    `accepted debt: ${debt.join(', ') || 'none'}.`,
);
if (errors.length > 0) process.exitCode = 1;
