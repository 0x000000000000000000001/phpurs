// Generate the module source map from module headers so it cannot drift.
// `--check` fails when the committed page differs from the sources.
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../..', import.meta.url));
const output = path.join(root, 'docs', 'compiler', 'source-map.md');
const check = process.argv.includes('--check');

async function walk(directory) {
  const entries = await fs.readdir(directory, { withFileTypes: true });
  const files = [];
  for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
    const full = path.join(directory, entry.name);
    if (entry.isDirectory()) files.push(...(await walk(full)));
    else if (entry.isFile() && entry.name.endsWith('.purs')) files.push(full);
  }
  return files;
}

const layers = [
  {
    title: 'CLI & Orchestration',
    namespace: '`Main`, `Main.*`',
    match: /^Main(\.|$)/,
    description:
      'CLI entry points, option parsing, workspace preparation, build orchestration, watch mode, and output finalization.',
  },
  {
    title: 'Core Leaf Modules',
    namespace: '`Phpurs.Budget`, `Phpurs.Hash`, `Phpurs.RuntimeNames`',
    match: /^Phpurs\.(Budget|Hash|RuntimeNames)$/,
    description:
      'Shared numeric safety valves, SHA-256 content fingerprints, and canonical PHP runtime helper identifiers available to every layer.',
  },
  {
    title: 'PHP AST',
    namespace: '`Phpurs.PhpAst`, `Phpurs.PhpAst.*`',
    match: /^Phpurs\.PhpAst(\.|$)/,
    description:
      'PHP AST definitions, structural traversals, free-variable memoization, AST node metrics, and mangled identifier names.',
  },
  {
    title: 'Frontend',
    namespace: '`Phpurs.Frontend.*`',
    match: /^Phpurs\.Frontend(\.|$)/,
    description:
      'Embedded `mu` compiler coordination, typed-module bridging, host capabilities, and Spago workspace source resolution.',
  },
  {
    title: 'Whole-Program Analysis',
    namespace: '`Phpurs.Analysis.*`',
    match: /^Phpurs\.Analysis(\.|$)/,
    description:
      'Whole-program Release declaration reachability and export-demand pruning powered by `Purlog.Demand`.',
  },
  {
    title: 'Foreign Function Interface',
    namespace: '`Phpurs.Foreign`, `Phpurs.Foreign.*`',
    match: /^Phpurs\.Foreign(\.|$)/,
    description:
      'Idiomatic and legacy `$exports` PHP FFI scanning, wrapper generation, and reviewed callback/traversal contracts.',
  },
  {
    title: 'TAST Optimization Passes',
    namespace: '`Phpurs.TastPass.*`',
    match: /^Phpurs\.TastPass(\.|$)/,
    description:
      'Pure typed-AST (`NeutralExpr`) optimization passes, shared pass protocol, generic deforestation, simplification, and local lambda-lifting.',
  },
  {
    title: 'Code Generation',
    namespace: '`Phpurs.CodeGen`, `Phpurs.CodeGen.*`',
    match: /^Phpurs\.CodeGen(\.|$)/,
    description:
      'Pass orchestration, TCO and binding-group analysis, expression lowering, primitive/ST/string intrinsics, and loop lowering.',
  },
  {
    title: 'PHP AST Optimization Passes',
    namespace: '`Phpurs.PhpPass.*`',
    match: /^Phpurs\.PhpPass(\.|$)/,
    description:
      'Post-lowering PHP AST optimizations: terminal inlining, nullable/reference rewrites, CAF hoisting, TCO record/string cursors, `Ord` specialization, and product return unboxing.',
  },
  {
    title: 'Printer & Runtime',
    namespace: '`Phpurs.Printer`, `Phpurs.Printer.*`',
    match: /^Phpurs\.Printer(\.|$)/,
    description:
      'PHP expression, declaration, exact-arity, currying, entrypoint, and shared runtime rendering.',
  },
  {
    title: 'Build, Cache & Parallel Execution',
    namespace: '`Phpurs.Build.*`',
    match: /^Phpurs\.Build(\.|$)/,
    description:
      'Content-addressed module caching, input capture, output ownership manifest, Composer merging, profiling, parallel workers, and watch polling.',
  },
];

function slug(heading) {
  return heading
    .trim()
    .toLowerCase()
    .replace(/<[^>]*>/g, '')
    .replace(/[`*_~]/g, '')
    .replace(/[^\p{L}\p{N}\s-]/gu, '')
    .replace(/\s+/g, '-');
}

const files = await walk(path.join(root, 'src'));
const grouped = layers.map((layer) => ({ ...layer, modules: [] }));
const unmatched = [];

for (const file of files) {
  const source = await fs.readFile(file, 'utf8');
  const relFromRoot = path.relative(root, file).split(path.sep).join('/');
  const moduleName = source.match(/^module\s+([\w.]+)/m)?.[1];
  if (!moduleName) {
    unmatched.push(`${relFromRoot} (missing module declaration)`);
    continue;
  }
  const bucket = grouped.find((layer) => layer.match.test(moduleName));
  if (!bucket) {
    unmatched.push(`${moduleName} (${relFromRoot})`);
    continue;
  }
  const moduleDeclIdx = source.search(/^module\s+/m);
  const preamble = moduleDeclIdx >= 0 ? source.slice(0, moduleDeclIdx) : source;
  const header = preamble
    .split('\n')
    .filter((line) => line.startsWith('-- |'))
    .map((line) => line.replace(/^-- \| ?/, ''))
    .join(' ')
    .trim();
  const sentenceEnd = header.match(/(?<!\be\.g|\bi\.e|\bvs)(?<!\b\d)\.(?:\s|$)/);
  const summary =
    (sentenceEnd ? header.slice(0, sentenceEnd.index + 1) : header).trim() || 'No module header.';
  bucket.modules.push({
    moduleName,
    path: path
      .relative(path.join(root, 'docs', 'compiler'), file)
      .split(path.sep)
      .join('/'),
    summary: summary.replace(/\|/g, '\\|'),
  });
}

if (unmatched.length > 0) {
  throw new Error(
    `docs-source-map: ${unmatched.length} module(s) do not match any known architectural layer:\n` +
      unmatched.map((item) => `  - ${item}`).join('\n'),
  );
}

for (const bucket of grouped) {
  bucket.modules.sort((a, b) => a.moduleName.localeCompare(b.moduleName));
}

const totalModules = grouped.reduce((sum, bucket) => sum + bucket.modules.length, 0);

const summaryRows = grouped.map(
  (bucket) =>
    `| [${bucket.title}](#${slug(bucket.title)}) | ${bucket.namespace} | ${bucket.modules.length} | ${bucket.description} |`,
);

const sectionBlocks = grouped.flatMap((bucket) => [
  `## ${bucket.title}`,
  '',
  bucket.description,
  '',
  '| Module | Responsibility |',
  '| --- | --- |',
  ...bucket.modules.map(
    (entry) => `| [\`${entry.moduleName}\`](${entry.path}) | ${entry.summary} |`,
  ),
  '',
]);

const page = [
  '# Source map',
  '',
  `Generated from module headers by \`npm run docs:source-map\` (${totalModules} modules across ${grouped.length} architectural layers). Do not edit by hand; \`npm run check:source-map\` fails when this page is stale.`,
  '',
  '## Layers',
  '',
  '| Layer | Namespace | Modules | Responsibility |',
  '| --- | --- | ---: | --- |',
  ...summaryRows,
  '',
  ...sectionBlocks,
].join('\n');

if (check) {
  let current = '';
  try {
    current = await fs.readFile(output, 'utf8');
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
  if (current !== page) {
    console.error('docs/compiler/source-map.md is stale; run npm run docs:source-map');
    process.exitCode = 1;
  } else {
    console.log(`source map: ${totalModules} modules across ${grouped.length} layers up to date.`);
  }
} else {
  await fs.mkdir(path.dirname(output), { recursive: true });
  await fs.writeFile(output, page);
  console.log(`source map: ${totalModules} modules across ${grouped.length} layers written.`);
}
