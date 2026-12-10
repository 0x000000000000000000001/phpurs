#!/usr/bin/env node
// End-to-end HTTP, SQLite persistence, and graceful shutdown test for task-list-api.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const exampleDir = fileURLToPath(new URL('.', import.meta.url));
const repoRoot = path.resolve(exampleDir, '../..');

const parseBin = () => {
  const idx = process.argv.indexOf('--bin');
  if (idx >= 0 && process.argv[idx + 1]) return path.resolve(process.argv[idx + 1]);
  const nativeBin = path.join(repoRoot, 'bin/phpurs-native');
  return fs.existsSync(nativeBin) ? nativeBin : path.join(repoRoot, 'bin/phpurs.js');
};

const startServer = (entrypoint, dbPath, jit) =>
  new Promise((resolve, reject) => {
    const phpArgs = jit
      ? ['-d', 'opcache.enable_cli=1', '-d', 'opcache.jit=tracing', entrypoint]
      : ['-d', 'opcache.enable_cli=0', entrypoint];
    const child = spawn('php', phpArgs, {
      env: { ...process.env, HOST: '127.0.0.1', PORT: '0', DB_PATH: dbPath },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    const timer = setTimeout(() => {
      child.kill('SIGKILL');
      reject(new Error(`Timed out waiting for LISTENING\nstdout: ${stdout}\nstderr: ${stderr}`));
    }, 10000);
    child.stdout.on('data', (chunk) => {
      stdout += chunk;
      const m = /LISTENING (http:\/\/[^\s]+)/.exec(stdout);
      if (m) {
        clearTimeout(timer);
        resolve({
          url: m[1],
          stop: () =>
            new Promise((res, rej) => {
              const stopTimer = setTimeout(() => {
                child.kill('SIGKILL');
                rej(new Error(`Timed out waiting for graceful STOPPED\nstdout: ${stdout}`));
              }, 5000);
              child.once('exit', (code) => {
                clearTimeout(stopTimer);
                res({ code, stdout, stderr });
              });
              child.kill('SIGTERM');
            }),
        });
      }
    });
    child.stderr.on('data', (chunk) => {
      stderr += chunk;
    });
    child.once('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`Server exited early (${code})\nstdout: ${stdout}\nstderr: ${stderr}`));
    });
  });

const request = async (baseUrl, method, route, body) => {
  const res = await fetch(baseUrl + route, {
    method,
    headers: body !== undefined ? { 'Content-Type': 'application/json' } : undefined,
    body,
  });
  const text = await res.text();
  return { status: res.status, text, json: text ? JSON.parse(text) : null };
};

const runScenario = async (bin, label, extraFlags, entrypointRel, jit) => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'phpurs-task-api-'));
  try {
    const outDir = path.join(tmp, 'output');
    const dbPath = path.join(tmp, 'tasks.db');
    execFileSync(bin, ['--main', 'Main', '--output', outDir, '-q', ...extraFlags], {
      cwd: exampleDir,
      stdio: 'inherit',
    });
    const entry = path.join(outDir, entrypointRel);

    // 1. Start server, exercise CRUD + error handling.
    const s1 = await startServer(entry, dbPath, jit);
    try {
      const health = await request(s1.url, 'GET', '/health');
      assert.equal(health.status, 200);
      assert.deepEqual(health.json, { status: 'ok' });

      const empty = await request(s1.url, 'GET', '/tasks');
      assert.equal(empty.status, 200);
      assert.deepEqual(empty.json, { tasks: [] });

      const badJson = await request(s1.url, 'POST', '/tasks', '{bad');
      assert.equal(badJson.status, 400);

      const emptyTitle = await request(s1.url, 'POST', '/tasks', JSON.stringify({ title: '   ' }));
      assert.equal(emptyTitle.status, 400);

      const created = await request(
        s1.url,
        'POST',
        '/tasks',
        JSON.stringify({ title: 'Ship phpurs 1.0' }),
      );
      assert.equal(created.status, 201);
      assert.deepEqual(created.json, { id: 1, title: 'Ship phpurs 1.0', done: false });

      const done = await request(s1.url, 'PATCH', '/tasks/1/done');
      assert.equal(done.status, 200);
      assert.deepEqual(done.json, { id: 1, title: 'Ship phpurs 1.0', done: true });

      const missing = await request(s1.url, 'PATCH', '/tasks/999/done');
      assert.equal(missing.status, 404);

      const unknown = await request(s1.url, 'GET', '/nope');
      assert.equal(unknown.status, 404);
    } finally {
      const stopped = await s1.stop();
      assert.equal(
        stopped.code,
        0,
        `expected exit 0; stdout=${stopped.stdout}; stderr=${stopped.stderr}`,
      );
      assert.match(stopped.stdout, /STOPPED/);
      assert.equal(stopped.stderr, '');
    }

    // 2. Restart server against the same SQLite DB and verify persistence + delete.
    const s2 = await startServer(entry, dbPath, jit);
    try {
      const persisted = await request(s2.url, 'GET', '/tasks');
      assert.equal(persisted.status, 200);
      assert.deepEqual(persisted.json, {
        tasks: [{ id: 1, title: 'Ship phpurs 1.0', done: true }],
      });

      const del = await request(s2.url, 'DELETE', '/tasks/1');
      assert.equal(del.status, 204);

      const delAgain = await request(s2.url, 'DELETE', '/tasks/1');
      assert.equal(delAgain.status, 404);

      const afterDel = await request(s2.url, 'GET', '/tasks');
      assert.deepEqual(afterDel.json, { tasks: [] });
    } finally {
      const stopped = await s2.stop();
      assert.equal(
        stopped.code,
        0,
        `expected exit 0; stdout=${stopped.stdout}; stderr=${stopped.stderr}`,
      );
      assert.match(stopped.stdout, /STOPPED/);
    }

    console.log(`task-list-api e2e OK (${label})`);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
};

const main = async () => {
  const bin = parseBin();
  // Verify standalone PHP syntax on every idiomatic FFI file.
  for (const rel of ['src/Task/Store.php', 'src/Task/Router.php', 'src/Server/Http.php']) {
    execFileSync('php', ['-l', path.join(exampleDir, rel)], { stdio: 'pipe' });
  }
  await runScenario(bin, 'release modular + JIT', [], 'Main/main.mod.php', true);
  await runScenario(
    bin,
    'release bundle-only + JIT',
    ['--bundle-only'],
    'Main/main.bundle.php',
    true,
  );
  await runScenario(bin, 'dev modular', ['--dev'], 'Main/main.mod.php', false);
};

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
