// Shared probed CLI build, execution, and cache-inspection driver for
// cache-cli.mjs and output-lifecycle.mjs.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { corefn, write, writeFixture } from './cache-inputs.mjs';
import { resolveCliBin, runPhp, snapshotFiles, temporaryRoot } from './cli.mjs';

export const cli = resolveCliBin({ requireJs: true });
export const probe = fileURLToPath(new URL('./cache-cli-probe.mjs', import.meta.url));
export const names = ['Library', 'Consumer', 'Main'];
export const old = new Date('2001-01-01T00:00:00Z');

export function fixture(t, prefix = 'phpurs-cache-cli-') {
  const root = temporaryRoot(t, prefix);
  writeFixture(root);
  return root;
}

export function build(root, args = ['--bundle'], options = {}) {
  write(
    root,
    'probe-config.json',
    JSON.stringify({ stats: path.join(root, 'probe.json'), ...options }),
  );
  const result = spawnSync(
    process.execPath,
    ['--import', probe, options.cli || cli, '--verbose', ...args],
    {
      cwd: root,
      encoding: 'utf8',
      timeout: 30000,
      maxBuffer: 2000000,
      env: {
        ...process.env,
        GOPURS_JOBS: options.jobs || '1',
        PHPURS_CLI_PROBE: path.join(root, 'probe-config.json'),
      },
    },
  );
  assert.equal(
    result.status,
    options.status ?? 0,
    (result.error || '') + result.stdout + result.stderr,
  );
  if (!options.allowDecodeError)
    assert.doesNotMatch(result.stderr, /Failed to decode|Failed to read purmeta/);
  const stats = result.stderr.match(/cache: (\d+) hits, (\d+) misses, (\d+) stores/);
  return {
    ...JSON.parse(fs.readFileSync(path.join(root, 'probe.json'), 'utf8')),
    generated: [...result.stdout.matchAll(/Generating PHP code for (\S+)/g)].map((m) => m[1]),
    counts: stats ? stats.slice(1).map(Number) : null,
    stderr: result.stderr,
  };
}

export function output(root, directory = 'output') {
  return snapshotFiles(root, directory);
}

export function execute(root, expected = '43\n', main = 'Main', directory = 'output') {
  let executed = 0;
  for (const entry of ['main.mod.php', 'main.bundle.php']) {
    const file = path.resolve(root, directory, main, entry);
    if (!fs.existsSync(file)) continue;
    const result = runPhp(root, file);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(result.stderr, '');
    assert.equal(result.stdout, expected);
    executed++;
  }
  assert.ok(executed > 0, `no entrypoint for ${main}`);
}

export function entries(root) {
  const directory = path.join(root, 'output/.phpurs-cache/v1');
  return fs.readdirSync(directory).map((file) => {
    const bytes = fs.readFileSync(path.join(directory, file));
    const header = JSON.parse(
      bytes.subarray(bytes.indexOf(10) + 1, bytes.indexOf(10, bytes.indexOf(10) + 1)).toString(),
    );
    return { ...header, file: path.join(directory, file) };
  });
}

export function writeMain(root, name, message) {
  const mod = corefn(name, [], [], ['main']);
  mod.foreignAnnotations.main = { type: 4 };
  write(root, `output/${name}/corefn.json`, JSON.stringify(mod));
  write(
    root,
    `src/${name}.php`,
    `<?php\n$exports["main"] = function() { echo ${JSON.stringify(message)}; };\n`,
  );
}
