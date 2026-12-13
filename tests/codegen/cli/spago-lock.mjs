// Verify spago.lock decoding for both plain strings and version-range dependency objects.
import assert from 'node:assert/strict';
import test from 'node:test';
import { Right, Left } from '../../../output/Data.Either/index.js';
import { decodeLockFile } from '../../../output/Phpurs.Frontend.SpagoLock/index.js';

test('spago.lock: decodes string and single-key range dependency entries', () => {
  const payload = JSON.stringify({
    workspace: {
      packages: {
        app: {
          path: './',
          core: {
            dependencies: ['prelude', { aff: '>=7.0.0 <9.0.0' }],
          },
          test: {
            dependencies: [{ spec: '>=7.0.0 <9.0.0' }, 'console'],
          },
        },
      },
    },
    packages: {
      aff: {
        type: 'git',
        rev: 'abc123',
        dependencies: ['prelude', { effect: '>=4.0.0 <5.0.0' }],
      },
    },
  });

  const decoded = decodeLockFile(payload);
  assert.ok(decoded instanceof Right, 'expected lock file to decode');
  assert.deepEqual(decoded.value0.workspacePackages.app.coreDeps, ['prelude', 'aff']);
  assert.deepEqual(decoded.value0.workspacePackages.app.testDeps, ['spec', 'console']);
  assert.deepEqual(decoded.value0.packages.aff.dependencies, ['prelude', 'effect']);
});

test('spago.lock: rejects empty dependency objects', () => {
  const payload = JSON.stringify({
    workspace: {
      packages: {
        app: {
          path: './',
          core: { dependencies: [{}] },
        },
      },
    },
    packages: {},
  });

  const decoded = decodeLockFile(payload);
  assert.ok(decoded instanceof Left, 'expected empty dependency object to fail');
});
