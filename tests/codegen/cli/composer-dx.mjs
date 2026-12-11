// Composer DX tests: nested output autoload resolution, strict --autoload-path
// failure, runtime missing-symbol hints, compile-time Composer & external FFI
// namespace diagnostics, and zero-Composer Aff execution via PhpursEventLoop.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import { relativeAutoloadPath } from '../../../output/Phpurs.Printer.EntryPoint/index.js';
import { extractExternalNamespaces } from '../../../output/Phpurs.Foreign.PhpScan/index.js';
import { corefn, write } from '../fixtures/cache-inputs.mjs';
import { resolveCliBin, runPhp, spawnCli, temporaryRoot } from '../fixtures/cli.mjs';

const cli = resolveCliBin();

function writeSimpleProject(root, phpBody, moduleName = 'Main', outputDir = 'output') {
  const input = corefn(
    moduleName,
    [],
    [
      {
        bindType: 'NonRec',
        annotation: { type: 4 },
        identifier: 'main',
        expression: {
          type: 'App',
          annotation: { type: 4 },
          abstraction: {
            type: 'Var',
            annotation: { type: 5 },
            value: { moduleName: [moduleName], identifier: 'emit' },
          },
          argument: {
            type: 'Literal',
            annotation: { type: 0 },
            value: { literalType: 'IntLiteral', value: 1 },
          },
        },
      },
    ],
    ['emit'],
  );
  write(root, `src/${moduleName}.php`, phpBody);
  write(root, `${outputDir}/${moduleName}/corefn.json`, JSON.stringify(input));
}

test('EntryPoint: relativeAutoloadPath handles default, nested, sibling, and absolute output dirs', () => {
  assert.equal(
    relativeAutoloadPath('')('output')('Main')('vendor/autoload.php'),
    '../../vendor/autoload.php',
  );
  assert.equal(
    relativeAutoloadPath('/proj')('build/php')('Main')('vendor/autoload.php'),
    '../../../vendor/autoload.php',
  );
  assert.equal(
    relativeAutoloadPath('/proj')('./a/b/c/')('App.Main')('vendor/autoload.php'),
    '../../../../vendor/autoload.php',
  );
  assert.equal(
    relativeAutoloadPath('/proj/app')('../dist')('Main')('vendor/autoload.php'),
    '../../app/vendor/autoload.php',
  );
  assert.equal(
    relativeAutoloadPath('/proj')('build/php')('Main')('custom/autoload.php'),
    '../../../custom/autoload.php',
  );
});

test('PhpScan: extractExternalNamespaces detects unguarded externals and skips guarded/builtins', () => {
  const guarded = `<?php
    if (\\class_exists(\\Revolt\\EventLoop::class)) {
      \\Revolt\\EventLoop::queue(fn() => null);
    }
    if (function_exists('\\\\Amp\\\\File\\\\read')) {
      \\Amp\\File\\read('x');
    }
    $r = new \\Random\\Randomizer();
    $f = \\Fiber::getCurrent();
  `;
  assert.deepEqual(extractExternalNamespaces(guarded), []);

  const unguarded = `<?php
    use Amp\\Future;
    use Amp\\Http\\Client\\HttpClientBuilder;
    use PhpAmqpLib\\Connection\\AMQPStreamConnection as Conn;
    use DateTimeImmutable;
    function fetch(string $url, Amp\\Cancellation $cancel): string {
      $c = new Conn();
      Future\\await([]);
      return \\Symfony\\Component\\Uid\\Uuid::v4()->toRfc4122();
    }
  `;
  assert.deepEqual(extractExternalNamespaces(unguarded), [
    'Amp\\Future',
    'Amp\\Http\\Client\\HttpClientBuilder',
    'PhpAmqpLib\\Connection\\AMQPStreamConnection',
    'Amp\\Cancellation',
    'Amp\\Future\\await',
    'Symfony\\Component\\Uid\\Uuid',
  ]);
});

test('CLI Composer DX: nested --output resolves root vendor/autoload.php and omits output/composer.json', (t) => {
  const root = temporaryRoot(t, 'phpurs-composer-nested-');
  writeSimpleProject(
    root,
    `<?php
    $exports['emit'] = function ($n) {
      return function () { echo defined('TEST_AUTOLOAD_OK') ? "loaded\\n" : "missing\\n"; };
    };
    `,
    'Main',
    'build/php',
  );
  write(root, 'vendor/autoload.php', "<?php define('TEST_AUTOLOAD_OK', true);\n");
  const res = spawnCli(['--main', 'Main', '--output', 'build/php', '--no-cache'], {
    cli,
    cwd: root,
  });
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.equal(fs.existsSync(path.join(root, 'build/php/composer.json')), false);
  const run = runPhp(root, path.join(root, 'build/php/Main/main.mod.php'));
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.equal(run.stdout, 'loaded\n');
});

test('CLI Composer DX: bundle mode loads vendor/autoload.php before top-level CAF initializers', (t) => {
  const root = temporaryRoot(t, 'phpurs-composer-bundle-caf-');
  write(
    root,
    'vendor/autoload.php',
    `<?php
namespace FakeVendor;
class Greeter { public static function hi(): string { return 'caf-ok'; } }
`,
  );
  write(
    root,
    'src/Main.purs',
    `module Main where
foreign import data Effect :: Type -> Type
data Unit = Unit
foreign import greet :: String -> String
foreign import emit :: String -> Effect Unit
banner :: String
banner = greet ""
main :: Effect Unit
main = emit banner
`,
  );
  write(
    root,
    'src/Main.php',
    `<?php
declare(strict_types=1);
function greet(string $_): string { return \\FakeVendor\\Greeter::hi(); }
function emit(string $s): void { echo $s . "\\n"; }
`,
  );
  write(root, 'spago.yaml', 'package:\n  name: bundle-caf\n  dependencies: []\nworkspace: {}\n');
  const build = spawnCli(['--main', 'Main', '--bundle', '--no-cache'], { cli, cwd: root });
  assert.equal(build.status, 0, build.stdout + build.stderr);
  for (const entry of ['output/Main/main.mod.php', 'output/Main/main.bundle.php']) {
    const run = runPhp(root, path.join(root, entry));
    assert.equal(run.status, 0, `${entry}: ${run.stdout}${run.stderr}`);
    assert.equal(run.stdout, 'caf-ok\n');
  }
});

test('CLI Composer DX: explicit missing --autoload-path fails immediately with clear error', (t) => {
  const root = temporaryRoot(t, 'phpurs-composer-missing-autoload-');
  writeSimpleProject(
    root,
    `<?php
    $exports['emit'] = function ($n) { return function () { echo "ok\\n"; }; };
    `,
  );
  const res = spawnCli(
    ['--main', 'Main', '--autoload-path', 'custom/missing-autoload.php', '--no-cache'],
    { cli, cwd: root },
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);
  const run = runPhp(root, path.join(root, 'output/Main/main.mod.php'));
  assert.equal(run.status, 1);
  assert.match(
    run.stderr,
    /FATAL: Composer autoload file not found: custom\/missing-autoload\.php/,
  );
  assert.match(run.stderr, /composer install/);
});

test('CLI Composer DX: runtime exception handler gives actionable Composer hints', (t) => {
  const root = temporaryRoot(t, 'phpurs-composer-runtime-hints-');
  writeSimpleProject(
    root,
    `<?php
    $exports['emit'] = function ($n) { return function () { new \\PhpAmqpLib\\Connection\\AMQPStreamConnection(); }; };
    `,
  );
  const build1 = spawnCli(['--main', 'Main', '--no-cache'], { cli, cwd: root });
  assert.equal(build1.status, 0, build1.stdout + build1.stderr);
  // Compile-time warning emitted too!
  assert.match(build1.stderr, /warning \[MissingComposerDependency\]/);
  assert.match(build1.stderr, /PhpAmqpLib\\Connection\\AMQPStreamConnection/);

  // 1. Without vendor/autoload.php
  const run1 = runPhp(root, path.join(root, 'output/Main/main.mod.php'));
  assert.equal(run1.status, 1);
  assert.match(
    run1.stdout,
    /FATAL: Class "PhpAmqpLib\\Connection\\AMQPStreamConnection" not found/,
  );
  assert.match(run1.stdout, /Hint: Composer autoload was not loaded\. Run `composer install`/);

  // 2. With vendor/autoload.php loaded, missing package
  write(root, 'vendor/autoload.php', '<?php\n');
  const run2 = runPhp(root, path.join(root, 'output/Main/main.mod.php'));
  assert.equal(run2.status, 1);
  assert.match(run2.stdout, /was not found in the loaded Composer autoloader/);
  assert.match(run2.stdout, /composer require/);
});

test('CLI Composer DX: compile-time warnings for missing autoload, missing installed prefix, and third-party manifests', (t) => {
  const root = temporaryRoot(t, 'phpurs-composer-compile-diag-');
  writeSimpleProject(
    root,
    `<?php
    use Amp\\Cancellation;
    function emit(int $n, ?Cancellation $c = null): void { echo $n; }
    `,
  );
  write(
    root,
    'composer.json',
    JSON.stringify({
      require: { php: '>=8.4', 'ext-json': '*', 'amphp/http-client': '^5.0' },
    }),
  );
  write(
    root,
    '.spago/p/third-party-1.0.0/composer.json',
    JSON.stringify({
      require: { 'acme/sdk': '^2.0' },
    }),
  );

  // 1. No vendor/autoload.php -> all 3 warnings fire
  const r1 = spawnCli(['--main', 'Main', '--no-cache'], { cli, cwd: root });
  assert.equal(r1.status, 0, r1.stdout + r1.stderr);
  assert.match(r1.stderr, /warning \[MissingComposerAutoload\]/);
  assert.match(r1.stderr, /amphp\/http-client/);
  assert.match(r1.stderr, /warning \[MissingComposerPackage\]/);
  assert.match(r1.stderr, /composer require acme\/sdk/);
  assert.match(r1.stderr, /warning \[MissingComposerDependency\]/);
  assert.match(r1.stderr, /Amp\\Cancellation/);

  // 2. Censoring suppresses them cleanly
  const rCensor = spawnCli(
    [
      '--main',
      'Main',
      '--no-cache',
      '--censor-codes',
      'MissingComposerAutoload,MissingComposerPackage,MissingComposerDependency',
    ],
    { cli, cwd: root },
  );
  assert.equal(rCensor.status, 0, rCensor.stdout + rCensor.stderr);
  assert.doesNotMatch(rCensor.stderr, /MissingComposer/);

  // 3. Once vendor/autoload.php and installed.json cover Amp\ and acme/sdk -> 0 warnings!
  write(root, 'vendor/autoload.php', '<?php\n');
  write(
    root,
    'vendor/composer/installed.json',
    JSON.stringify({
      packages: [
        { name: 'amphp/amp', autoload: { 'psr-4': { 'Amp\\': 'src' } } },
        { name: 'acme/sdk', autoload: { 'psr-4': { 'Acme\\': 'src' } } },
      ],
    }),
  );
  const r2 = spawnCli(['--main', 'Main', '--no-cache'], { cli, cwd: root });
  assert.equal(r2.status, 0, r2.stdout + r2.stderr);
  assert.doesNotMatch(r2.stderr, /MissingComposer/);
});

test('Aff zero-Composer fallback: EntryPoint drains PhpursEventLoop without Revolt', (t) => {
  const affPhp = path.resolve(process.cwd(), '../phpurs-aff/src/Effect/Aff.php');
  if (!fs.existsSync(affPhp)) return;
  const root = temporaryRoot(t, 'phpurs-aff-fallback-e2e-');
  write(
    root,
    'src/Main.php',
    `<?php
    require_once '${affPhp.replace(/\\/g, '\\\\').replace(/'/g, "\\'")}';
    $exports['emit'] = function ($n) {
      return function () {
        \\PhpursEventLoop::delay(0.01, function () { echo "timer-done\\n"; });
        \\PhpursEventLoop::queue(function () { echo "queued\\n"; });
      };
    };
    `,
  );
  const input = corefn(
    'Main',
    [],
    [
      {
        bindType: 'NonRec',
        annotation: { type: 4 },
        identifier: 'main',
        expression: {
          type: 'App',
          annotation: { type: 4 },
          abstraction: {
            type: 'Var',
            annotation: { type: 5 },
            value: { moduleName: ['Main'], identifier: 'emit' },
          },
          argument: {
            type: 'Literal',
            annotation: { type: 0 },
            value: { literalType: 'IntLiteral', value: 1 },
          },
        },
      },
    ],
    ['emit'],
  );
  write(root, 'output/Main/corefn.json', JSON.stringify(input));
  const res = spawnCli(['--main', 'Main', '--no-cache'], { cli, cwd: root });
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.doesNotMatch(res.stderr, /MissingComposer/);
  const run = spawnSync(
    'php',
    ['-d', 'opcache.enable_cli=0', path.join(root, 'output/Main/main.mod.php')],
    {
      cwd: root,
      encoding: 'utf8',
      timeout: 10000,
    },
  );
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.equal(run.stdout, 'queued\ntimer-done\n');
});
