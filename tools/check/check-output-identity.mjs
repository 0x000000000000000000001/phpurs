#!/usr/bin/env node
// Compare two emitted PHP output trees, compare a tree against a SHA-256
// manifest, or verify byte-for-byte identity between the JS and native hosts.
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const VERSION = 1;
const MAX_REPORT = 50;

const usage = () => {
  console.error(`Usage:
  node tools/check/check-output-identity.mjs snapshot <root> <manifest> [--ignore <glob>]
  node tools/check/check-output-identity.mjs compare  <root> <manifest> [--ignore <glob>]
  node tools/check/check-output-identity.mjs diff     <baseline-root> <current-root> [--ignore <glob>]
  node tools/check/check-output-identity.mjs hosts --js <bin> --native <bin> --project <dir> [--main Main] [--dev] [--bundle]`);
};

const toPosix = (p) => p.split(path.sep).join('/');
const sha256 = (p) => createHash('sha256').update(fs.readFileSync(p)).digest('hex');

const globToRegExp = (pattern) => {
  let source = '';
  for (let i = 0; i < pattern.length; i += 1) {
    const ch = pattern[i];
    if (ch === '*') {
      if (pattern[i + 1] === '*') {
        if (pattern[i + 2] === '/') {
          source += '(?:.*/)?';
          i += 2;
        } else {
          source += '.*';
          i += 1;
        }
      } else {
        source += '[^/]*';
      }
    } else if (ch === '?') {
      source += '[^/]';
    } else if ('\\^$+.()|{}[]'.includes(ch)) {
      source += `\\${ch}`;
    } else {
      source += ch;
    }
  }
  return new RegExp(`^${source}$`);
};

const compileIgnores = (patterns) =>
  patterns.map((pattern) => ({
    matches: globToRegExp(pattern),
    anyDepth: !pattern.includes('/'),
  }));

const isIgnored = (rel, ignores) =>
  ignores.some(
    ({ matches, anyDepth }) => matches.test(rel) || (anyDepth && matches.test(path.basename(rel))),
  );

const walk = (root) => {
  const entries = new Map();
  const visit = (directory) => {
    for (const name of fs.readdirSync(directory).sort()) {
      const absolute = path.join(directory, name);
      const rel = toPosix(path.relative(root, absolute));
      const stats = fs.lstatSync(absolute);
      if (stats.isSymbolicLink()) {
        entries.set(rel, `symlink:${fs.readlinkSync(absolute)}`);
      } else if (stats.isDirectory()) {
        visit(absolute);
      } else if (stats.isFile()) {
        entries.set(rel, `sha256:${sha256(absolute)}`);
      }
    }
  };
  visit(root);
  return entries;
};

const compareMaps = (expected, actual, ignores) => {
  const differences = [];
  for (const [rel, value] of expected) {
    if (isIgnored(rel, ignores)) continue;
    if (!actual.has(rel)) differences.push({ kind: 'missing', path: rel });
    else if (actual.get(rel) !== value) differences.push({ kind: 'changed', path: rel });
  }
  for (const rel of actual.keys()) {
    if (expected.has(rel) || isIgnored(rel, ignores)) continue;
    differences.push({ kind: 'extra', path: rel });
  }
  differences.sort((a, b) => a.path.localeCompare(b.path));
  return differences;
};

const reportDifferences = (label, differences, maxReport) => {
  if (differences.length === 0) return true;
  console.error(`${label}: ${differences.length} difference(s):`);
  for (const diff of differences.slice(0, maxReport)) {
    console.error(`  ${diff.kind.padEnd(7)} ${diff.path}`);
  }
  if (differences.length > maxReport) {
    console.error(`  ... ${differences.length - maxReport} more`);
  }
  return false;
};

const parseArgs = (argv) => {
  const command = argv[0];
  const positional = [];
  const ignores = [];
  const opts = {
    maxReport: MAX_REPORT,
    js: null,
    native: null,
    project: null,
    main: 'Main',
    dev: false,
    bundle: false,
  };
  for (let i = 1; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--ignore') ignores.push(argv[++i]);
    else if (a === '--max-report') {
      const value = Number(argv[++i]);
      if (!Number.isInteger(value) || value < 1) {
        throw new Error('--max-report must be a positive integer');
      }
      opts.maxReport = value;
    } else if (a === '--js') opts.js = path.resolve(argv[++i]);
    else if (a === '--native') opts.native = path.resolve(argv[++i]);
    else if (a === '--project') opts.project = path.resolve(argv[++i]);
    else if (a === '--main') opts.main = argv[++i];
    else if (a === '--dev') opts.dev = true;
    else if (a === '--bundle') opts.bundle = true;
    else if (a === '-h' || a === '--help') {
      usage();
      process.exit(0);
    } else if (a.startsWith('-')) {
      throw new Error(`Unknown option: ${a}`);
    } else {
      positional.push(a);
    }
  }
  return { command, positional, ignores, opts };
};

const runHostsComparison = (opts, extraIgnores) => {
  if (!opts.js || !opts.native || !opts.project) {
    throw new Error('hosts mode requires --js <bin>, --native <bin>, and --project <dir>');
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-host-identity-'));
  try {
    const jsOut = path.join(tmp, 'js-out');
    const nativeOut = path.join(tmp, 'native-out');
    const commonFlags = ['--main', opts.main, '--no-cache', '-q'];
    if (opts.dev) commonFlags.push('--dev');
    if (opts.bundle) commonFlags.push('--bundle');

    execFileSync(opts.js, [...commonFlags, '--output', jsOut], {
      cwd: opts.project,
      stdio: 'inherit',
    });
    execFileSync(opts.native, [...commonFlags, '--output', nativeOut], {
      cwd: opts.project,
      stdio: 'inherit',
    });

    const ignores = compileIgnores(['.mu-cache/**', '.phpurs-cache/**', ...extraIgnores]);
    const jsTree = walk(jsOut);
    const nativeTree = walk(nativeOut);
    const comparedCount = [...jsTree.keys()].filter((rel) => !isIgnored(rel, ignores)).length;
    const diffs = compareMaps(jsTree, nativeTree, ignores);
    if (
      !reportDifferences(
        `JS vs native host mismatch (${path.basename(opts.project)})`,
        diffs,
        opts.maxReport,
      )
    ) {
      process.exit(1);
    }
    const modeLabel = [opts.dev ? 'dev' : 'release', opts.bundle ? '+bundle' : 'modular'].join(' ');
    console.log(
      `Host identity OK (${path.basename(opts.project)}, ${modeLabel}): ${comparedCount} file(s) byte-for-byte identical.`,
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
};

const main = () => {
  const { command, positional, ignores, opts } = parseArgs(process.argv.slice(2));
  if (!command) {
    usage();
    process.exit(1);
  }
  const compiledIgnores = compileIgnores(ignores);
  if (command === 'snapshot') {
    const [root, manifestPath] = positional;
    if (!root || !manifestPath) throw new Error('snapshot requires <root> <manifest>');
    const entries = walk(path.resolve(root));
    const files = Object.fromEntries(
      [...entries.entries()].filter(([rel]) => !isIgnored(rel, compiledIgnores)),
    );
    fs.mkdirSync(path.dirname(path.resolve(manifestPath)), { recursive: true });
    fs.writeFileSync(
      path.resolve(manifestPath),
      `${JSON.stringify({ version: VERSION, algorithm: 'sha256', files }, null, 2)}\n`,
    );
    console.log(`Snapshot written (${Object.keys(files).length} files): ${manifestPath}`);
  } else if (command === 'compare') {
    const [root, manifestPath] = positional;
    if (!root || !manifestPath) throw new Error('compare requires <root> <manifest>');
    const manifest = JSON.parse(fs.readFileSync(path.resolve(manifestPath), 'utf8'));
    if (manifest.version !== VERSION || manifest.algorithm !== 'sha256') {
      throw new Error(`Unsupported manifest format: ${manifestPath}`);
    }
    const expected = new Map(Object.entries(manifest.files));
    const actual = walk(path.resolve(root));
    const diffs = compareMaps(expected, actual, compiledIgnores);
    if (!reportDifferences('Output manifest mismatch', diffs, opts.maxReport)) process.exit(1);
    console.log(`Output identity OK: ${expected.size} file(s) matched ${manifestPath}`);
  } else if (command === 'diff') {
    const [left, right] = positional;
    if (!left || !right) throw new Error('diff requires <baseline-root> <current-root>');
    const expected = walk(path.resolve(left));
    const actual = walk(path.resolve(right));
    const diffs = compareMaps(expected, actual, compiledIgnores);
    if (!reportDifferences('Output tree mismatch', diffs, opts.maxReport)) process.exit(1);
    const compared = [...expected.keys()].filter((rel) => !isIgnored(rel, compiledIgnores)).length;
    console.log(`Output trees identical: ${compared} file(s).`);
  } else if (command === 'hosts') {
    runHostsComparison(opts, ignores);
  } else {
    throw new Error(`Unknown command: ${command}`);
  }
};

try {
  main();
} catch (err) {
  console.error(`[check-output-identity] error: ${err.message}`);
  process.exit(1);
}
