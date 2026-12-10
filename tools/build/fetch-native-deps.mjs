#!/usr/bin/env node
// Fetch the pinned Go support libraries declared in gopurs/bootstrap-sources.json
// for clean CI builds of `phpurs-native`.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

function parseArg(name, fallback) {
  const idx = process.argv.indexOf(name);
  return idx >= 0 && idx + 1 < process.argv.length ? process.argv[idx + 1] : fallback;
}

const rawManifest = parseArg('--manifest', '');
const rawDest = parseArg('--dest', '');
if (!rawManifest || !rawDest) {
  console.error(
    'Usage: node tools/build/fetch-native-deps.mjs --manifest <bootstrap-sources.json> --dest <dir>',
  );
  process.exit(1);
}
const manifestPath = path.resolve(rawManifest);
const destDir = path.resolve(rawDest);

const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
fs.mkdirSync(destDir, { recursive: true });

for (const [name, entry] of Object.entries(manifest.libraries ?? {})) {
  const targetDir = path.join(destDir, `gopurs-${name}`);
  if (fs.existsSync(targetDir)) continue;
  fs.mkdirSync(targetDir, { recursive: true });
  execFileSync('git', ['init', '-q'], { cwd: targetDir, stdio: 'inherit' });
  execFileSync('git', ['remote', 'add', 'origin', entry.url], { cwd: targetDir, stdio: 'inherit' });
  execFileSync('git', ['fetch', '--depth', '1', 'origin', entry.rev], {
    cwd: targetDir,
    stdio: 'inherit',
  });
  execFileSync('git', ['checkout', '-q', 'FETCH_HEAD'], { cwd: targetDir, stdio: 'inherit' });
}

console.log(
  `Fetched ${Object.keys(manifest.libraries ?? {}).length} gopurs support libraries into ${destDir}`,
);
