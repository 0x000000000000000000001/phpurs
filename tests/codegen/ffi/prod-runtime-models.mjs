// Verify production PHP runtime models: worker-mode multi-request CAF hygiene,
// OPcache JIT modular/bundle execution, and cooperative Aff cancellation hygiene.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../../..', import.meta.url));
const cliBin = fs.existsSync(path.join(root, 'bin/phpurs-native'))
  ? path.join(root, 'bin/phpurs-native')
  : path.join(root, 'bin/phpurs.js');

test('prod runtime: worker-mode multi-request loop keeps CAFs immutable and isolates request state', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-worker-hygiene-'));
  try {
    fs.mkdirSync(path.join(dir, 'src'), { recursive: true });
    fs.writeFileSync(
      path.join(dir, 'spago.yaml'),
      'package:\n  name: worker-test\n  dependencies: []\nworkspace: {}\n',
    );
    fs.writeFileSync(
      path.join(dir, 'src/Handler.purs'),
      `module Handler (Request, Response, handle, main) where

foreign import data Effect :: Type -> Type
data Unit = Unit

type Request = { id :: Int, label :: String }
type Response = { id :: Int, summary :: String, checksum :: Int }

foreign import addInt :: Int -> Int -> Int
foreign import mulInt :: Int -> Int -> Int
foreign import catStr :: String -> String -> String
foreign import showInt :: Int -> String
foreign import runWorkerLoop :: (Request -> Response) -> Effect Unit

-- Pure CAF reused across every worker request.
baseFactor :: Int
baseFactor = addInt 10 3

compute :: Int -> Int -> Int
compute 0 acc = acc
compute n acc = compute (addInt n (-1)) (addInt acc n)

handle :: Request -> Response
handle req =
  let
    total = addInt (compute req.id 0) (mulInt req.id baseFactor)
  in
    { id: req.id
    , summary: catStr (catStr req.label ":") (showInt total)
    , checksum: total
    }

main :: Effect Unit
main = runWorkerLoop handle
`,
    );
    fs.writeFileSync(
      path.join(dir, 'src/Handler.php'),
      `<?php
declare(strict_types=1);

namespace WorkerTest;

function addInt(int $a, int $b): int { return $a + $b; }
function mulInt(int $a, int $b): int { return $a * $b; }
function catStr(string $a, string $b): string { return $a . $b; }
function showInt(int $n): string { return (string) $n; }

function runWorkerLoop(callable $handler): void {
    // Simulate FrankenPHP / long-running worker handling 100 sequential requests
    // inside a single PHP process with shared CAFs and isolated per-request records.
    for ($i = 1; $i <= 100; $i++) {
        $req = (object) ['id' => $i, 'label' => 'req-' . $i];
        $resp = $handler($req);
        $expected = (int) (($i * ($i + 1)) / 2) + ($i * 13);
        if ($resp->id !== $i || $resp->checksum !== $expected || $resp->summary !== "req-{$i}:{$expected}") {
            throw new \\RuntimeException("State mismatch on request {$i}: " . \\json_encode($resp));
        }
    }
    echo "WORKER_OK_100\\n";
}
`,
    );

    execFileSync(cliBin, ['--main', 'Handler', '--bundle', '-q'], { cwd: dir, stdio: 'inherit' });

    for (const [entry, jit] of [
      ['output/Handler/main.mod.php', false],
      ['output/Handler/main.mod.php', true],
      ['output/Handler/main.bundle.php', true],
    ]) {
      const phpArgs = jit
        ? ['-d', 'opcache.enable_cli=1', '-d', 'opcache.jit=tracing', entry]
        : ['-d', 'opcache.enable_cli=0', entry];
      const res = spawnSync('php', phpArgs, { cwd: dir, encoding: 'utf8' });
      assert.equal(res.status, 0, res.stderr || res.stdout);
      assert.equal(res.stderr, '');
      assert.equal(res.stdout, 'WORKER_OK_100\n');
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
