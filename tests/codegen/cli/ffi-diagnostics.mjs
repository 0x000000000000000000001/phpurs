// Compile-time FFI diagnostics, missing-project guidance, and concise output.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { spagoPackageName } from '../../../output/Phpurs.Build.FfiDiagnostics/index.js';
import { Just, Nothing } from '../../../output/Data.Maybe/index.js';
import { spawnCli, temporaryRoot } from '../fixtures/cli.mjs';

function runCli(args, cwd, extraEnv = {}) {
  return spawnCli(args, { cwd, env: extraEnv });
}

function writeFile(dir, rel, content) {
  const full = path.join(dir, rel);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, content);
}

test('spagoPackageName extracts package names from Spago 1.x and legacy paths', () => {
  assert.deepEqual(
    spagoPackageName('.spago/p/arrays-7.3.0/src/Data/Array.purs'),
    new Just('arrays'),
  );
  assert.deepEqual(
    spagoPackageName('.spago/p/foldable-traversable-6.0.0/src/Data/Foldable.purs'),
    new Just('foldable-traversable'),
  );
  assert.deepEqual(
    spagoPackageName('/abs/.spago/p/unsafe-coerce-6.0.0-rc.1/src/Unsafe/Coerce.purs'),
    new Just('unsafe-coerce'),
  );
  assert.deepEqual(spagoPackageName('.spago/prelude/src/Prelude.purs'), new Just('prelude'));
  assert.deepEqual(spagoPackageName('src/Main.purs'), Nothing.value);
});

test('cli: empty directory reports friendly init hint and --help has no em-dash', (t) => {
  const dir = temporaryRoot(t, 'phpurs-empty-dir-');
  const res = runCli(['--main', 'Main'], dir);
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /no spago\.yaml, --sources, or pre-generated output\/ found/);
  assert.match(res.stderr, /phpurs init/);

  const help = runCli(['--help'], dir);
  assert.equal(help.status, 0);
  assert.ok(!help.stdout.includes('\u2014'), '--help must not contain em-dash');
});

test('cli: concise stderr by default and detailed phase timings under --verbose', (t) => {
  const dir = temporaryRoot(t, 'phpurs-concise-');
  const appDir = path.join(dir, 'hello');
  assert.equal(runCli(['init', appDir], dir).status, 0);

  const plain = runCli(['--main', 'Main'], appDir);
  assert.equal(plain.status, 0, plain.stderr);
  assert.match(plain.stderr, /\[phpurs\] backend total: \d+ ms/);
  assert.doesNotMatch(plain.stderr, /\[phpurs\] mu frontend:/);
  assert.doesNotMatch(plain.stderr, /\[phpurs\] prepare:/);
  assert.doesNotMatch(plain.stderr, /\[phpurs\] optimize \+ emit:/);
  assert.doesNotMatch(plain.stderr, /\[phpurs\] finalize:/);

  const verbose = runCli(['--verbose', '--main', 'Main'], appDir);
  assert.equal(verbose.status, 0, verbose.stderr);
  assert.match(verbose.stderr, /\[phpurs\] mu:/);
  assert.match(verbose.stderr, /\[phpurs\] mu frontend: \d+ ms/);
  assert.match(verbose.stderr, /\[phpurs\] prepare: \d+ ms/);
  assert.match(verbose.stderr, /\[phpurs\] optimize \+ emit: \d+ ms/);
  assert.match(verbose.stderr, /\[phpurs\] finalize: \d+ ms/);
  assert.match(verbose.stderr, /\[phpurs\] backend total: \d+ ms/);
});

test('cli: compile-time warnings for missing PHP FFI file, missing idiomatic export, and Spago JS packages', (t) => {
  const dir = temporaryRoot(t, 'phpurs-ffi-diag-');
  writeFile(dir, 'spago.yaml', 'package:\n  name: diag-demo\n  dependencies: []\n');
  writeFile(
    dir,
    'src/Greet.purs',
    `module Greet where
foreign import greet :: String -> String
`,
  );
  writeFile(
    dir,
    'src/Main.purs',
    `module Main where
import Greet (greet)
foreign import data Effect :: Type -> Type
data Unit = Unit
foreign import emit :: String -> Effect Unit
main :: Effect Unit
main = emit (greet "phpurs")
`,
  );
  writeFile(
    dir,
    'src/Main.php',
    `<?php
declare(strict_types=1);
function emit(string $s): void { echo $s . PHP_EOL; }
`,
  );

  // 1. Missing src/Greet.php completely
  const missingFile = runCli(['--main', 'Main'], dir);
  assert.equal(missingFile.status, 0, missingFile.stderr);
  assert.match(
    missingFile.stderr,
    /\[phpurs\] warning \[MissingPhpFfiModule\]: Greet declares foreign imports \(greet\) but src\/Greet\.php was not found\./,
  );

  // --strict turns the FFI warning into a compile error
  const strictMissing = runCli(['--strict', '--main', 'Main'], dir);
  assert.notEqual(strictMissing.status, 0);
  assert.match(strictMissing.stderr, /failed under --strict with 1 FFI warning/);

  // --censor-codes silences the warning and passes --strict
  const censored = runCli(
    ['--strict', '--censor-codes', 'MissingPhpFfiModule', '--main', 'Main'],
    dir,
  );
  assert.equal(censored.status, 0, censored.stderr);
  assert.doesNotMatch(censored.stderr, /MissingPhpFfiModule/);

  // 2. Typo inside idiomatic src/Greet.php
  writeFile(
    dir,
    'src/Greet.php',
    `<?php
declare(strict_types=1);
function greet_typo(string $name): string { return "Hi " . $name; }
`,
  );
  const missingExport = runCli(['--main', 'Main'], dir);
  assert.equal(missingExport.status, 0, missingExport.stderr);
  assert.match(
    missingExport.stderr,
    /\[phpurs\] warning \[MissingPhpFfiExport\]: Greet\.greet is declared as a foreign import but not found in src\/Greet\.php \(found: greet_typo\)\./,
  );

  const strictExport = runCli(['--strict', '--main', 'Main'], dir);
  assert.notEqual(strictExport.status, 0);
  assert.match(strictExport.stderr, /failed under --strict with 1 FFI warning/);

  // 3. Fix src/Greet.php -> zero warnings under --strict
  writeFile(
    dir,
    'src/Greet.php',
    `<?php
declare(strict_types=1);
function greet(string $name): string { return "Hi " . $name; }
`,
  );
  const fixed = runCli(['--strict', '--main', 'Main'], dir);
  assert.equal(fixed.status, 0, fixed.stderr);
  assert.doesNotMatch(fixed.stderr, /MissingPhpFfi/);

  // 4. Spago JS-only package (sibling .js present under .spago/p/arrays-7.3.0)
  const jsDir = temporaryRoot(t, 'phpurs-ffi-spago-js-');
  writeFile(
    jsDir,
    '.spago/p/arrays-7.3.0/src/Data/Array.purs',
    `module Data.Array where
foreign import length :: forall a. Array a -> Int
`,
  );
  writeFile(
    jsDir,
    '.spago/p/arrays-7.3.0/src/Data/Array.js',
    'export const length = xs => xs.length;\n',
  );
  writeFile(
    jsDir,
    'src/Main.purs',
    `module Main where
import Data.Array (length)
foreign import data Effect :: Type -> Type
data Unit = Unit
foreign import emitInt :: Int -> Effect Unit
main :: Effect Unit
main = emitInt (length [1, 2, 3])
`,
  );
  writeFile(
    jsDir,
    'src/Main.php',
    `<?php
declare(strict_types=1);
function emitInt(int $n): void { echo $n . PHP_EOL; }
`,
  );
  const jsWarn = runCli(
    [
      '--sources',
      'src/**/*.purs',
      '--sources',
      '.spago/p/arrays-7.3.0/src/**/*.purs',
      '--main',
      'Main',
    ],
    jsDir,
  );
  assert.equal(jsWarn.status, 0, jsWarn.stderr);
  assert.match(
    jsWarn.stderr,
    /\[phpurs\] warning \[MissingPhpFfiModule\]: package 'arrays' uses JavaScript FFI \(Data\.Array\) with no PHP FFI files\./,
  );
  assert.match(jsWarn.stderr, /phpurs-arrays/);
});
