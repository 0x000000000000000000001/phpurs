#!/usr/bin/env node
// Release smoke verification for a compiled phpurs binary (or JS host fallback):
// checks --version, --help, `phpurs init`, modular + bundle execution, idiomatic FFI,
// and `install.sh --from-file`.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../..', import.meta.url));
const pkg = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));

function parseArg(name, fallback) {
  const idx = process.argv.indexOf(name);
  return idx >= 0 && idx + 1 < process.argv.length ? process.argv[idx + 1] : fallback;
}

const binPath = path.resolve(root, parseArg('--bin', 'bin/phpurs-native'));
assert.ok(fs.existsSync(binPath), `phpurs executable not found: ${binPath}`);

const runBin = (args, opts = {}) => execFileSync(binPath, args, { encoding: 'utf8', ...opts });

// 1. --version & --help
const versionOut = runBin(['--version']).trim();
assert.equal(versionOut, `phpurs ${pkg.version}`, `unexpected --version output: ${versionOut}`);
const helpOut = runBin(['--help']);
assert.ok(helpOut.includes('phpurs init'), 'help must document `phpurs init`');

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-release-smoke-'));
try {
  // 2. install.sh --from-file
  const installDir = path.join(tmp, 'installed-bin');
  execFileSync('sh', [path.join(root, 'install.sh'), '--from-file', binPath, '--dir', installDir], {
    encoding: 'utf8',
  });
  const installedBin = path.join(installDir, 'phpurs');
  assert.ok(fs.existsSync(installedBin), 'install.sh did not copy binary');
  assert.equal(
    execFileSync(installedBin, ['--version'], { encoding: 'utf8' }).trim(),
    `phpurs ${pkg.version}`,
  );

  // 3. phpurs init + modular & bundle compile + PHP execution
  const helloDir = path.join(tmp, 'hello');
  execFileSync(installedBin, ['init', helloDir], { encoding: 'utf8' });
  execFileSync(installedBin, ['--main', 'Main', '--bundle'], { cwd: helloDir, encoding: 'utf8' });
  const modOut = execFileSync('php', ['-d', 'opcache.enable_cli=0', 'output/Main/main.mod.php'], {
    cwd: helloDir,
    encoding: 'utf8',
  });
  const bundleOut = execFileSync(
    'php',
    ['-d', 'opcache.enable_cli=0', 'output/Main/main.bundle.php'],
    { cwd: helloDir, encoding: 'utf8' },
  );
  assert.equal(modOut, 'Hello from phpurs!\nfib(35) = 9227465\n');
  assert.equal(bundleOut, modOut);

  // 4. Idiomatic PHP FFI: attributes, associative array -> record, strict_types=1
  const ffiDir = path.join(tmp, 'idiomatic-ffi');
  fs.mkdirSync(path.join(ffiDir, 'src'), { recursive: true });
  fs.writeFileSync(
    path.join(ffiDir, 'spago.yaml'),
    'package:\n  name: idiomatic-smoke\n  dependencies: []\n',
  );
  fs.writeFileSync(
    path.join(ffiDir, 'src/Main.purs'),
    `module Main where

foreign import data Effect :: Type -> Type
data Unit = Unit

foreign import empty :: { label :: String, count :: Int }
foreign import formatPair :: { label :: String, count :: Int } -> String
foreign import emitLine :: String -> Effect Unit

main :: Effect Unit
main = emitLine (formatPair empty)
`,
  );
  fs.writeFileSync(
    path.join(ffiDir, 'src/Main.php'),
    `<?php
declare(strict_types=1);

namespace Smoke\\Ffi;

#[\\PhpursExport('empty')]
const DEFAULT_PAIR = ['label' => 'phpurs-smoke', 'count' => 7];

function formatPair(object $pair): string
{
    return $pair->label . ':' . $pair->count;
}

function emitLine(string $line): void
{
    echo $line . PHP_EOL;
}
`,
  );
  execFileSync(installedBin, ['--main', 'Main', '--bundle'], { cwd: ffiDir, encoding: 'utf8' });
  for (const entry of ['output/Main/main.mod.php', 'output/Main/main.bundle.php']) {
    const out = execFileSync('php', ['-d', 'opcache.enable_cli=0', entry], {
      cwd: ffiDir,
      encoding: 'utf8',
    });
    assert.equal(out, 'phpurs-smoke:7\n', `unexpected output for ${entry}: ${out}`);
  }

  // 5. Checked-in examples/hello-world and examples/hello-ffi
  const expectedExamples = [
    ['examples/hello-world', 'Hello from phpurs!\nfib(35) = 9227465\n'],
    ['examples/hello-ffi', 'default: phpurs (v1)\nupdated: phpurs-php8 (v2)\nsum: 42\n'],
  ];
  for (const [relDir, expectedOut] of expectedExamples) {
    const outDir = path.join(tmp, relDir.replaceAll('/', '-'));
    execFileSync(installedBin, ['--main', 'Main', '--bundle', '--output', outDir], {
      cwd: path.join(root, relDir),
      encoding: 'utf8',
    });
    for (const entry of ['Main/main.mod.php', 'Main/main.bundle.php']) {
      const out = execFileSync('php', ['-d', 'opcache.enable_cli=0', path.join(outDir, entry)], {
        encoding: 'utf8',
      });
      assert.equal(out, expectedOut, `unexpected output for ${relDir} (${entry}): ${out}`);
    }
  }

  console.log(`Release smoke passed for ${binPath} (phpurs ${pkg.version})`);
} finally {
  fs.rmSync(tmp, { recursive: true, force: true });
}
