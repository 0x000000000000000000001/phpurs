// CLI output lifecycle and ownership manifest tests: obsolete file retirement,
// main selection, mode switching preservation, user-edit protection, corrupt
// manifest refusal, and retryable cleanup failures.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { corefn, write } from '../fixtures/cache-inputs.mjs';
import { runPhp } from '../fixtures/cli.mjs';
import {
  build,
  entries,
  execute,
  fixture as baseFixture,
  names,
  old,
  output,
  writeMain,
} from '../fixtures/cache-cli-driver.mjs';

const fixture = (t) => baseFixture(t, 'phpurs-lifecycle-cli-');

// Rebuild only the current inputs at the SAME paths, without prior generated
// output, ownership history or cache. Restore the cached tree even on failure.
function matchesFreshUncached(root, args, mains = { Main: '43\n' }, directory = 'output') {
  const cached = output(root, directory);
  for (const [main, expected] of Object.entries(mains)) execute(root, expected, main, directory);
  const target = path.resolve(root, directory);
  const saved = path.join(root, 'saved-output');
  fs.renameSync(target, saved);
  try {
    fs.mkdirSync(target, { recursive: true });
    for (const entry of fs.readdirSync(saved, { withFileTypes: true })) {
      if (entry.isDirectory() && fs.existsSync(path.join(saved, entry.name, 'corefn.json'))) {
        write(
          root,
          path.relative(root, path.join(target, entry.name, 'corefn.json')),
          fs.readFileSync(path.join(saved, entry.name, 'corefn.json')),
        );
      }
    }
    assert.equal(build(root, [...args, '--no-cache']).counts, null);
    assert.deepEqual(
      output(root, directory),
      cached,
      'fresh uncached file sets, PHP, Composer and ownership must agree',
    );
    for (const [main, expected] of Object.entries(mains)) execute(root, expected, main, directory);
  } finally {
    fs.rmSync(target, { recursive: true, force: true });
    fs.renameSync(saved, target);
  }
}

test('CLI lifecycle: deleting only CoreFn removes owned PHP on a full hit and refreshes Composer', (t) => {
  const root = fixture(t);
  build(root);
  const original = output(root);
  const retired = corefn('Retired', [], [], ['main']);
  retired.foreignAnnotations.main = { type: 4 };
  retired.modulePath = 'packages/retired/src/Retired.purs';
  write(root, 'src/Retired.php', '<?php\n$exports["main"] = function() { echo "retired\\n"; };\n');
  write(root, 'packages/retired/composer.json', '{"require":{"fixture/retired":"^1"}}');
  write(root, 'output/Retired/corefn.json', JSON.stringify(retired));
  assert.deepEqual(build(root).counts, [0, 4, 4]);
  assert.ok(fs.existsSync(path.join(root, 'output/Retired/index.php')));
  assert.equal(JSON.parse(output(root)['composer.json']).require['fixture/retired'], '^1');
  const cacheFiles = entries(root).map((entry) => entry.file);
  fs.unlinkSync(path.join(root, 'output/Retired/corefn.json'));
  const removed = build(root);
  assert.deepEqual(removed.counts, [3, 0, 0]);
  assert.deepEqual(removed.generated, []);
  assert.equal(fs.existsSync(path.join(root, 'output/Retired/index.php')), false);
  assert.deepEqual(output(root), original);
  assert.deepEqual(
    entries(root).map((entry) => entry.file),
    cacheFiles,
    'content-addressed states remain reusable',
  );
  matchesFreshUncached(root, ['--bundle']);
  write(root, 'output/Retired/corefn.json', JSON.stringify(retired));
  assert.deepEqual(build(root).counts, [4, 0, 0]);
  fs.unlinkSync(path.join(root, 'output/Retired/corefn.json'));
  const uncached = build(root, ['--bundle', '--no-cache']);
  assert.equal(uncached.counts, null);
  assert.deepEqual(uncached.generated, names);
  assert.deepEqual(output(root), original, 'uncached builds also retire obsolete owned PHP');
  execute(root);
  for (const name of names) fs.unlinkSync(path.join(root, `output/${name}/corefn.json`));
  assert.deepEqual(build(root).counts, [0, 0, 0]);
  assert.deepEqual(Object.keys(output(root)), [
    '.phpurs-outputs.json',
    'bundle.php',
    'composer.json',
  ]);
  matchesFreshUncached(root, ['--bundle'], {});
});

test('CLI lifecycle: main selection, automatic discovery, lost exports and deleted mains match fresh builds', (t) => {
  const root = fixture(t);
  writeMain(root, 'Alternate', 'alternate\n');
  for (const [main, counts] of [
    [null, [0, 4, 4]],
    ['Alternate', [0, 1, 1]],
    ['Main', [0, 3, 3]],
    [null, [4, 0, 0]],
  ]) {
    const args = ['--bundle', ...(main ? ['--main', main] : [])];
    const result = build(root, args);
    assert.deepEqual(result.counts, counts);
    const expected = main
      ? { [main]: main === 'Main' ? '43\n' : 'alternate\n' }
      : { Main: '43\n', Alternate: 'alternate\n' };
    matchesFreshUncached(root, args, expected);
  }
  const mainFile = path.join(root, 'output/Main/corefn.json');
  const main = JSON.parse(fs.readFileSync(mainFile));
  main.exports = main.exports.filter((name) => name !== 'main');
  fs.writeFileSync(mainFile, JSON.stringify(main));
  build(root);
  assert.equal(fs.existsSync(path.join(root, 'output/Main/main.mod.php')), false);
  assert.equal(fs.existsSync(path.join(root, 'output/Main/main.bundle.php')), false);
  assert.equal(fs.existsSync(path.join(root, 'output/Main/index.php')), false);
  matchesFreshUncached(root, ['--bundle'], { Alternate: 'alternate\n' });

  fs.unlinkSync(path.join(root, 'output/Alternate/corefn.json'));
  assert.deepEqual(build(root).counts, [0, 3, 3]);
  assert.equal(fs.existsSync(path.join(root, 'output/Alternate/index.php')), false);
  assert.equal(fs.existsSync(path.join(root, 'output/Alternate/main.mod.php')), false);
  assert.equal(fs.existsSync(path.join(root, 'output/Alternate/main.bundle.php')), false);
  assert.ok(fs.existsSync(path.join(root, 'output/bundle.php')));
  matchesFreshUncached(root, ['--bundle'], {});
  const library = runPhp(root, 'output/bundle.php');
  assert.equal(library.status, 0, library.stdout + library.stderr);
  assert.equal(library.stdout + library.stderr, '');
});

for (const bundleOnly of [false, true]) {
  test(`CLI lifecycle: disabled outputs survive deletion until their mode resumes (${bundleOnly ? 'bundle-only' : 'modular'})`, (t) => {
    const root = fixture(t);
    writeMain(root, 'Alternate', 'alternate\n');
    const directory = bundleOnly ? 'generated/php' : 'output';
    if (bundleOnly) {
      fs.mkdirSync(path.join(root, 'generated'));
      fs.renameSync(path.join(root, 'output'), path.join(root, directory));
    }
    const withOutput = (args) => [...args, '--output', path.resolve(root, directory)];
    build(root, withOutput(['--bundle']));
    const before = output(root, directory);
    const preserved = Object.keys(before).filter((file) =>
      bundleOnly ? /index\.php$|main\.mod\.php$/.test(file) : /bundle\.php$/.test(file),
    );
    for (const file of preserved) fs.utimesSync(path.join(root, directory, file), old, old);
    fs.unlinkSync(path.join(root, directory, 'Main/corefn.json'));
    const nextArgs = withOutput(bundleOnly ? ['--bundle-only', '--main', 'Alternate'] : []);
    build(root, [nextArgs.join(' ')]);
    for (const file of preserved) {
      assert.deepEqual(fs.readFileSync(path.join(root, directory, file)), before[file], file);
      assert.equal(fs.statSync(path.join(root, directory, file)).mtimeMs, old.getTime(), file);
    }
    const obsolete = bundleOnly
      ? ['Main/main.bundle.php', 'bundle.php']
      : ['Main/index.php', 'Main/main.mod.php'];
    for (const file of obsolete)
      assert.equal(fs.existsSync(path.join(root, directory, file)), false, file);
    assert.deepEqual(build(root, nextArgs).counts, [1, 0, 0]);
    const finalArgs = withOutput(['--bundle']);
    build(root, finalArgs);
    matchesFreshUncached(root, finalArgs, { Alternate: 'alternate\n' }, directory);
  });
}

test('CLI lifecycle: missing or non-exported explicit main fails before any emission, with and without cache', (t) => {
  const root = fixture(t);
  build(root);
  const before = output(root);
  for (const noCache of [[], ['--no-cache']]) {
    for (const [main, message] of [
      ['Missing', /Main module Missing was not loaded/],
      ['Library', /Module Library does not export main/],
    ]) {
      const result = build(root, ['--bundle', '--main', main, ...noCache], { status: 1 });
      assert.match(result.stderr, message);
      assert.deepEqual(result.generated, []);
      assert.deepEqual(result.writes, []);
      assert.deepEqual(output(root), before);
    }
  }
});

test('CLI lifecycle: incomplete or duplicate input defers cleanup; emission failures retain prior ownership', (t) => {
  const root = fixture(t);
  writeMain(root, 'Retired', 'retired\n');
  build(root);
  fs.unlinkSync(path.join(root, 'output/Retired/corefn.json'));
  write(root, 'output/Broken/corefn.json', '{');
  const incomplete = build(root, ['--bundle'], { allowDecodeError: true });
  assert.match(incomplete.stderr, /cache disabled: Incomplete or duplicate/);
  assert.ok(fs.existsSync(path.join(root, 'output/Retired/index.php')));
  fs.rmSync(path.join(root, 'output/Broken'), { recursive: true });
  write(
    root,
    'output/Duplicate/corefn.json',
    fs.readFileSync(path.join(root, 'output/Library/corefn.json')),
  );
  assert.match(build(root).stderr, /cache disabled: Incomplete or duplicate/);
  assert.ok(fs.existsSync(path.join(root, 'output/Retired/index.php')));
  fs.rmSync(path.join(root, 'output/Duplicate'), { recursive: true });
  const manifest = fs.readFileSync(path.join(root, 'output/.phpurs-outputs.json'));
  fs.unlinkSync(path.join(root, 'output/Main/index.php'));
  fs.mkdirSync(path.join(root, 'output/Main/index.php'));
  assert.match(build(root, ['--bundle'], { status: 1 }).stderr, /optimize \+ emit: .*\(failed\)/);
  assert.deepEqual(fs.readFileSync(path.join(root, 'output/.phpurs-outputs.json')), manifest);
  assert.ok(fs.existsSync(path.join(root, 'output/Retired/index.php')));
  fs.rmdirSync(path.join(root, 'output/Main/index.php'));
  build(root);
  assert.equal(fs.existsSync(path.join(root, 'output/Retired/index.php')), false);
  matchesFreshUncached(root, ['--bundle']);
});

test('CLI lifecycle: obsolete user edits, untracked PHP and replaced symlinks are preserved', (t) => {
  const root = fixture(t);
  for (const name of ['Edited', 'Linked', 'Moved', 'Missing']) writeMain(root, name, name + '\n');
  build(root);
  const edited = path.join(root, 'output/Edited/index.php');
  const original = fs.readFileSync(edited);
  const modified = Buffer.from(original);
  modified[1] = 0xff;
  fs.writeFileSync(edited, modified);
  fs.utimesSync(edited, old, old);
  write(root, 'output/Edited/helper.php', '<?php // user file\n');
  fs.copyFileSync(path.join(root, 'output/Linked/index.php'), path.join(root, 'linked.php'));
  fs.unlinkSync(path.join(root, 'output/Linked/index.php'));
  fs.symlinkSync(path.join(root, 'linked.php'), path.join(root, 'output/Linked/index.php'));
  fs.unlinkSync(path.join(root, 'output/Missing/index.php'));
  for (const name of ['Edited', 'Linked', 'Moved', 'Missing'])
    fs.unlinkSync(path.join(root, `output/${name}/corefn.json`));
  fs.renameSync(path.join(root, 'output/Moved'), path.join(root, 'moved'));
  fs.symlinkSync(path.join(root, 'moved'), path.join(root, 'output/Moved'));
  const moved = fs.readFileSync(path.join(root, 'moved/index.php'));
  const result = build(root);
  assert.deepEqual(result.counts, [0, 3, 3]);
  assert.deepEqual(fs.readFileSync(edited), modified);
  assert.equal(fs.statSync(edited).mtimeMs, old.getTime());
  assert.equal(
    fs.readFileSync(path.join(root, 'output/Edited/helper.php'), 'utf8'),
    '<?php // user file\n',
  );
  assert.ok(fs.lstatSync(path.join(root, 'output/Linked/index.php')).isSymbolicLink());
  assert.deepEqual(fs.readFileSync(path.join(root, 'moved/index.php')), moved);
  assert.equal(fs.existsSync(path.join(root, 'output/Edited/main.mod.php')), false);
  const owned = JSON.parse(fs.readFileSync(path.join(root, 'output/.phpurs-outputs.json'))).files;
  assert.equal(
    owned.some((entry) => /^(Edited|Linked|Moved|Missing)\//.test(entry.path)),
    false,
  );
  fs.writeFileSync(edited, original);
  assert.deepEqual(build(root).counts, [3, 0, 0]);
  assert.deepEqual(fs.readFileSync(edited), original);
  execute(root);
});

test('CLI lifecycle: missing or damaged ownership metadata cannot authorize deletion', (t) => {
  const root = fixture(t);
  const manifest = path.join(root, 'output/.phpurs-outputs.json');
  for (const damage of ['missing', 'json', 'version', 'path']) {
    writeMain(root, 'Retired', 'retired\n');
    build(root);
    fs.unlinkSync(path.join(root, 'output/Retired/corefn.json'));
    const before = fs.readFileSync(path.join(root, 'output/Retired/index.php'));
    const previous = JSON.parse(fs.readFileSync(manifest));
    if (damage === 'missing') fs.unlinkSync(manifest);
    else if (damage === 'json') fs.writeFileSync(manifest, '{');
    else if (damage === 'version')
      fs.writeFileSync(manifest, JSON.stringify({ ...previous, version: 99 }));
    else
      fs.writeFileSync(
        manifest,
        JSON.stringify({
          ...previous,
          files: [...previous.files, { ...previous.files[0], path: '../index.php' }],
        }),
      );
    build(root);
    assert.deepEqual(fs.readFileSync(path.join(root, 'output/Retired/index.php')), before, damage);
    assert.equal(
      JSON.parse(fs.readFileSync(manifest)).files.some((entry) =>
        entry.path.startsWith('Retired/'),
      ),
      false,
    );
  }
});

test('CLI lifecycle: cleanup and atomic ownership publication errors fail and remain retryable', (t) => {
  const root = fixture(t);
  writeMain(root, 'Retired', 'retired\n');
  build(root);
  const manifest = path.join(root, 'output/.phpurs-outputs.json');
  const before = fs.readFileSync(manifest);
  fs.unlinkSync(path.join(root, 'output/Retired/corefn.json'));
  for (const failure of [
    { operation: 'readFileSync', file: manifest, code: 'EIO' },
    { operation: 'unlinkSync', file: path.join(root, 'output/Retired/index.php'), code: 'EACCES' },
    { operation: 'renameSync', file: manifest, code: 'ENOSPC' },
  ]) {
    const result = build(root, ['--bundle'], { status: 1, failure });
    assert.match(result.stderr, new RegExp('fixture I/O failure: ' + failure.code));
    assert.match(result.stderr, /finalize: .*\(failed\)/);
    assert.deepEqual(fs.readFileSync(manifest), before);
    assert.deepEqual(
      fs.readdirSync(path.dirname(manifest)).filter((file) => file.endsWith('.tmp')),
      [],
    );
  }
  assert.deepEqual(build(root).counts, [3, 0, 0]);
  assert.equal(fs.existsSync(path.join(root, 'output/Retired/index.php')), false);
  matchesFreshUncached(root, ['--bundle']);
  fs.utimesSync(manifest, old, old);
  build(root);
  assert.equal(fs.statSync(manifest).mtimeMs, old.getTime(), 'unchanged manifest is not rewritten');
});
