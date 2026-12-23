import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  parseArgs,
  runPrivateCorpusGate,
  selectLatestArtifact,
} from '../../../tools/check/private-corpus-gate.mjs';

const scriptPath = fileURLToPath(
  new URL('../../../tools/check/private-corpus-gate.mjs', import.meta.url),
);
const SHA = 'a'.repeat(40);

function jsonResponse(status, body) {
  return {
    ok: status >= 200 && status < 300,
    status,
    async json() {
      return body;
    },
  };
}

test('private-corpus-gate --help prints usage and exits 0', () => {
  const res = spawnSync(process.execPath, [scriptPath, '--help'], { encoding: 'utf8' });
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, /Usage:/);
});

test('private-corpus-gate dispatch skips when credentials are missing and optional', async () => {
  const logs = [];
  const opts = parseArgs(['--backend', 'phpurs', '--repo', 'org/phpurs', '--sha', SHA], {});
  const result = await runPrivateCorpusGate(opts, {
    env: {},
    fetchImpl: async () => {
      throw new Error('fetch must not be called when skipped');
    },
    log: (msg) => logs.push(msg),
  });
  assert.deepEqual(result, { ok: true, skipped: true, state: 'unconfigured' });
  assert.match(logs.join('\n'), /skipping private-corpus\/phpurs/i);
});

test('private-corpus-gate dispatch fails when required without credentials', async () => {
  const opts = parseArgs(
    ['--backend', 'phpurs', '--repo', 'org/phpurs', '--sha', SHA, '--require'],
    {},
  );
  await assert.rejects(
    () => runPrivateCorpusGate(opts, { env: {}, log: () => {} }),
    /REQUIRE_PRIVATE_CORPUS=true/,
  );
});

test('private-corpus-gate dispatches and awaits sanitized success without leaking private repo', async () => {
  let now = Date.parse('2026-12-23T10:00:00Z');
  const logs = [];
  let polls = 0;

  const result = await runPrivateCorpusGate(
    parseArgs(
      [
        '--backend',
        'phpurs',
        '--repo',
        'org/phpurs',
        '--sha',
        SHA,
        '--run-id',
        '77',
        '--artifact',
        'phpurs-native-linux-amd64',
        '--asset-pattern',
        'phpurs-native',
        '--timeout-seconds',
        '120',
        '--poll-seconds',
        '10',
      ],
      {},
    ),
    {
      env: { PRIVATE_CORPUS_TOKEN: 'tok', PRIVATE_CORPUS_REPO: 'org/hidden-corpus' },
      fetchImpl: async (url, init = {}) => {
        if (init.method === 'POST') return jsonResponse(204, null);
        polls++;
        if (polls === 1) {
          return jsonResponse(200, [
            {
              context: 'private-corpus/phpurs',
              state: 'failure',
              updated_at: '2026-12-23T09:50:00Z',
            },
            {
              context: 'private-corpus/phpurs',
              state: 'pending',
              updated_at: '2026-12-23T10:00:05Z',
            },
          ]);
        }
        return jsonResponse(200, [
          {
            context: 'private-corpus/phpurs',
            state: 'success',
            updated_at: '2026-12-23T10:01:00Z',
          },
        ]);
      },
      sleepImpl: async (ms) => {
        now += ms;
      },
      nowImpl: () => now,
      log: (msg) => logs.push(msg),
    },
  );
  assert.deepEqual(result, { ok: true, skipped: false, state: 'success' });
  assert.ok(!logs.join('\n').includes('hidden-corpus'));
});

test('private-corpus-gate verify mode checks commit status and selectLatestArtifact filters attempts', async () => {
  const opts = parseArgs(
    ['--mode', 'verify', '--backend', 'phpurs', '--repo', 'org/phpurs', '--sha', SHA],
    {},
  );
  await assert.rejects(
    () =>
      runPrivateCorpusGate(opts, {
        env: { PRIVATE_CORPUS_TOKEN: 'tok', PRIVATE_CORPUS_REPO: 'org/secret' },
        fetchImpl: async () => jsonResponse(200, []),
        log: () => {},
      }),
    /Missing required private-corpus\/phpurs/,
  );
  const passed = await runPrivateCorpusGate(opts, {
    env: { PRIVATE_CORPUS_TOKEN: 'tok', PRIVATE_CORPUS_REPO: 'org/secret' },
    fetchImpl: async () =>
      jsonResponse(200, [
        { context: 'private-corpus/phpurs', state: 'success', updated_at: '2026-12-23T10:00:00Z' },
      ]),
    log: () => {},
  });
  assert.deepEqual(passed, { ok: true, skipped: false, state: 'success' });

  const best = selectLatestArtifact(
    [
      { name: 'candidate-linux-amd64-attempt-1', expired: false, head_sha: SHA },
      { name: 'candidate-linux-amd64-attempt-2', expired: false, head_sha: SHA },
    ],
    { prefix: 'candidate-linux-amd64', sha: SHA, maxAttempt: 2 },
  );
  assert.deepEqual(best, { attempt: 2, name: 'candidate-linux-amd64-attempt-2' });
});
