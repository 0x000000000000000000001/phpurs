#!/usr/bin/env node
// Fetch pinned sibling `phpurs-*` libraries declared in bootstrap-sources.json.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = fileURLToPath(new URL('../..', import.meta.url));
const manifestPath = path.join(rootDir, 'bootstrap-sources.json');

const CORE_20 = [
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
  const opts = {
    dest: path.resolve(rootDir, '..'),
    only: null,
    jobs: 6,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--dest') opts.dest = path.resolve(argv[++i]);
    else if (a === '--only') opts.only = argv[++i];
    else if (a === '--jobs' || a === '-j') opts.jobs = Math.max(1, Number(argv[++i]));
    else if (a === '-h' || a === '--help') {
      console.log(
        'Usage: node tools/test/fetch-phpurs-libs.mjs [--dest <dir>] [--only core|a,b,c] [--jobs 6]',
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
};

const runGit = (args, cwd) =>
  new Promise((resolve, reject) => {
    const child = spawn('git', args, { cwd, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (d) => {
      stdout += d;
    });
    child.stderr.on('data', (d) => {
      stderr += d;
    });
    child.on('error', reject);
    child.on('close', (code) => {
      if (code === 0) resolve(stdout.trim());
      else reject(new Error(`git ${args.join(' ')} failed (${code}): ${stderr || stdout}`));
    });
  });

const fetchOne = async (dest, name, entry) => {
  const dir = path.join(dest, `phpurs-${name}`);
  if (fs.existsSync(path.join(dir, '.git'))) {
    const head = await runGit(['rev-parse', 'HEAD'], dir).catch(() => '');
    if (head === entry.rev) return 'cached';
    await runGit(['fetch', '--depth', '1', 'origin', entry.rev], dir);
    await runGit(['checkout', '-q', 'FETCH_HEAD'], dir);
    return 'updated';
  }
  fs.mkdirSync(dir, { recursive: true });
  await runGit(['init', '-q'], dir);
  await runGit(['remote', 'add', 'origin', entry.url], dir);
  await runGit(['fetch', '--depth', '1', 'origin', entry.rev], dir);
  await runGit(['checkout', '-q', 'FETCH_HEAD'], dir);
  return 'fetched';
};

const main = async () => {
  const opts = parseArgs(process.argv.slice(2));
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  const allEntries = Object.entries(manifest.libraries ?? {});
  const wanted =
    opts.only === null
      ? allEntries
      : opts.only === 'core'
        ? allEntries.filter(([name]) => CORE_20.includes(name))
        : allEntries.filter(([name]) => opts.only.split(',').includes(name));

  fs.mkdirSync(opts.dest, { recursive: true });
  let cursor = 0;
  let fetched = 0;
  let cached = 0;
  let updated = 0;
  const worker = async () => {
    while (cursor < wanted.length) {
      const [name, entry] = wanted[cursor++];
      const state = await fetchOne(opts.dest, name, entry);
      if (state === 'fetched') fetched += 1;
      else if (state === 'updated') updated += 1;
      else cached += 1;
    }
  };
  await Promise.all(Array.from({ length: Math.min(opts.jobs, wanted.length) }, worker));
  console.log(
    `phpurs-* libraries ready in ${opts.dest}: ${wanted.length} total (${fetched} fetched, ${updated} updated, ${cached} already pinned).`,
  );
};

main().catch((err) => {
  console.error(`[fetch-phpurs-libs] error: ${err.message}`);
  process.exit(1);
});
