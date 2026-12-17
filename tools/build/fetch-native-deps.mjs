#!/usr/bin/env node
// Fetch pinned native-host support libraries declared in a purust or gopurs
// bootstrap-sources.json manifest for clean CI builds of `phpurs-native`.
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

function parseArg(name, fallback) {
  const idx = process.argv.indexOf(name);
  return idx >= 0 && idx + 1 < process.argv.length ? process.argv[idx + 1] : fallback;
}

const rawManifest = parseArg('--manifest', '');
const rawDest = parseArg('--dest', '');
const prefix = parseArg('--prefix', 'gopurs-');
const concurrency = Math.max(1, Number(parseArg('--jobs', '8')) || 8);

if (!rawManifest || !rawDest) {
  console.error(
    'Usage: node tools/build/fetch-native-deps.mjs --manifest <bootstrap-sources.json> --dest <dir> [--prefix <prefix>] [--jobs <n>]',
  );
  process.exit(1);
}

const manifestPath = path.resolve(rawManifest);
const destDir = path.resolve(rawDest);
const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
fs.mkdirSync(destDir, { recursive: true });

const entries = Object.entries(manifest.libraries ?? {});
let nextIdx = 0;

async function fetchOne(name, entry) {
  const targetDir = path.join(destDir, `${prefix}${name}`);
  if (fs.existsSync(targetDir)) return;
  fs.mkdirSync(targetDir, { recursive: true });
  await execFileAsync('git', ['init', '-q'], { cwd: targetDir });
  await execFileAsync('git', ['remote', 'add', 'origin', entry.url], { cwd: targetDir });
  await execFileAsync('git', ['fetch', '--depth', '1', 'origin', entry.rev], { cwd: targetDir });
  await execFileAsync('git', ['checkout', '-q', 'FETCH_HEAD'], { cwd: targetDir });
}

async function worker() {
  while (nextIdx < entries.length) {
    const idx = nextIdx++;
    const [name, entry] = entries[idx];
    await fetchOne(name, entry);
  }
}

await Promise.all(Array.from({ length: Math.min(concurrency, entries.length) }, () => worker()));

console.log(`Fetched ${entries.length} ${prefix}* support libraries into ${destDir}`);
