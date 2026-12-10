// CLI persistent cache invalidation, hit/miss equivalence, capture safety,
// and failure fallback tests. (Output lifecycle/ownership tests live in output-lifecycle.mjs.)
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { corefn, write } from '../fixtures/cache-inputs.mjs';
import {
  build,
  cli,
  entries,
  execute,
  fixture,
  names,
  old,
  output,
  writeMain,
} from '../fixtures/cache-cli-driver.mjs';

function matchesUncached(root, args = ['--bundle']) {
  const cached = output(root);
  const flags = args.flatMap((arg) => arg.split(' '));
  const bundleOnly = flags.includes('--bundle-only');
  const bundle = bundleOnly || flags.includes('--bundle');
  for (const file of Object.keys(cached)) {
    if (file === 'bundle.php' && flags.includes('--main')) continue;
    if (
      file === 'composer.json' ||
      (!bundleOnly && /index\.php$|main\.mod\.php$/.test(file)) ||
      (bundle && /bundle\.php$/.test(file))
    ) {
      fs.unlinkSync(path.join(root, 'output', file));
    }
  }
  const uncached = build(root, [...args, '--no-cache']);
  assert.equal(uncached.counts, null);
  const actual = output(root);
  assert.deepEqual(Object.keys(actual), Object.keys(cached));
  for (const file of Object.keys(cached))
    assert.ok(actual[file].equals(cached[file]), `different uncached bytes: ${file}`);
}

for (const args of [
  [],
  ['--bundle'],
  ['--bundle-only'],
  ['--bundle --bundle-only --main Main --output ./output'],
]) {
  test(`CLI cache: cold/hot/uncached equivalence and output repair ${args.join(' ') || 'modular'}`, (t) => {
    const root = fixture(t);
    const cold = build(root, args);
    assert.deepEqual(cold.generated, names);
    assert.deepEqual(cold.counts, [0, 3, 3]);
    const expected = output(root);
    for (const file of Object.keys(expected).filter((f) => f.endsWith('.php')))
      fs.utimesSync(path.join(root, 'output', file), old, old);
    const hot = build(root, args, { jobs: '4' });
    assert.deepEqual(hot.counts, [3, 0, 0]);
    assert.deepEqual(hot.generated, []);
    assert.deepEqual(
      hot.writes.filter((f) => f.endsWith('.php')),
      [],
    );
    assert.deepEqual(
      hot.reads.filter((f) => f.endsWith('corefn.json')).sort(),
      names
        .map(
          (n) =>
            `${args.length === 1 && args[0].includes('--output') ? './output' : 'output'}/${n}/corefn.json`,
        )
        .sort(),
    );
    assert.deepEqual(hot.reads.filter((f) => f.startsWith('src/')).sort(), [
      'src/Library.php',
      'src/Main.php',
    ]);
    for (const file of Object.keys(expected).filter((f) => f.endsWith('.php')))
      assert.equal(fs.statSync(path.join(root, 'output', file)).mtimeMs, old.getTime());
    const php = Object.keys(expected).filter((f) => f.endsWith('.php'));
    fs.unlinkSync(path.join(root, 'output', php[0]));
    write(root, 'output/' + php.at(-1), '<?php // damaged');
    assert.deepEqual(build(root, args).counts, [3, 0, 0]);
    assert.deepEqual(output(root), expected);
    execute(root);
    matchesUncached(root, args);
  });
}

test('CLI cache: CoreFn bytes, dependency constants and module directives invalidate the suffix', (t) => {
  const root = fixture(t);
  build(root);
  const consumerBefore = fs.readFileSync(path.join(root, 'output/Consumer/index.php'));
  const file = path.join(root, 'output/Library/corefn.json');
  const bytes = fs.readFileSync(file);
  const changed = bytes.toString().replace('"value":42', '"value":43');
  assert.notEqual(changed, bytes.toString());
  assert.equal(Buffer.byteLength(changed), bytes.length);
  fs.utimesSync(file, old, old);
  fs.writeFileSync(file, changed);
  fs.utimesSync(file, old, old);
  assert.deepEqual(build(root).generated, names);
  assert.notDeepEqual(
    fs.readFileSync(path.join(root, 'output/Consumer/index.php')),
    consumerBefore,
  );
  execute(root, '44\n');
  matchesUncached(root);
  fs.appendFileSync(path.join(root, 'output/Main/corefn.json'), '\n');
  assert.deepEqual(build(root).generated, ['Main']);
  const mod = JSON.parse(fs.readFileSync(file, 'utf8'));
  mod.comments = [{ LineComment: '@inline export keep always' }];
  fs.writeFileSync(file, JSON.stringify(mod));
  assert.deepEqual(build(root).generated, names);
  matchesUncached(root);
  execute(root, '44\n');
});

test('CLI cache: FFI edits, UTF-8 bytes, missing/empty sources and winning paths are recaptured', (t) => {
  const root = fixture(t);
  build(root);
  const file = path.join(root, 'src/Main.php');
  fs.appendFileSync(file, '// \uFFFD\n');
  assert.deepEqual(build(root).generated, ['Main']);
  const before = fs.readFileSync(file);
  const i = before.indexOf(Buffer.from('\uFFFD'));
  fs.writeFileSync(
    file,
    Buffer.concat([before.subarray(0, i), Buffer.from([255]), before.subarray(i + 3)]),
  );
  fs.utimesSync(file, old, old);
  const rawChange = build(root);
  assert.deepEqual(rawChange.generated, ['Main']);
  assert.deepEqual(
    rawChange.writes.filter((f) => f.endsWith('.php')),
    [],
    'equal decoded PHP still has distinct raw FFI keys',
  );
  matchesUncached(root);
  execute(root);

  const missing = corefn('Z.Missing', [], [], ['add', 'main']);
  missing.foreignAnnotations.main = { type: 4 };
  write(root, 'output/Z.Missing/corefn.json', JSON.stringify(missing));
  build(root);
  write(root, 'Z.Missing.php', '');
  assert.deepEqual(build(root).generated, ['Z.Missing']);
  write(
    root,
    'Z.Missing.php',
    '<?php if (getenv("PHPURS_NEVER") === "1") $exports["main"] = function() {}; $exports["add"] = function($a, $b) { return $a + $b; };',
  );
  assert.deepEqual(build(root).generated, ['Z.Missing']);
  write(root, 'src/Z.Missing.php', fs.readFileSync(path.join(root, 'Z.Missing.php')));
  assert.deepEqual(
    build(root).generated,
    ['Z.Missing'],
    'same content at a new winning path misses',
  );
  fs.unlinkSync(path.join(root, 'src/Z.Missing.php'));
  assert.deepEqual(build(root).counts, [4, 0, 0]);
  fs.unlinkSync(path.join(root, 'Z.Missing.php'));
  assert.deepEqual(build(root).counts, [4, 0, 0]);
  matchesUncached(root);
});

test('CLI cache: each effective option, compiler identity and host compatibility partitions reuse', (t) => {
  const root = fixture(t);
  build(root);
  for (const args of [
    ['--bundle', '--main', 'Main'],
    ['--bundle', '--autoload-path', 'vendor/autoload.php'],
    ['--bundle', '--autoload-path', 'vendor/other.php'],
    ['--bundle', '--output', './output'],
    ['--bundle', '--ffi', 'alternate-ffi'],
    ['--bundle-only'],
    [],
  ]) {
    assert.deepEqual(build(root, args).counts, [0, 3, 3], args.join(' '));
    assert.deepEqual(build(root, args).counts, [3, 0, 0]);
    matchesUncached(root, args);
  }
  assert.deepEqual(
    build(root, ['--bundle', '--ffi', '.']).counts,
    [3, 0, 0],
    'equivalent effective roots reuse keys',
  );
  assert.deepEqual(build(root, ['--bundle'], { host: { arch: 'fixture-arch' } }).counts, [0, 3, 3]);
  const alternate = path.join(root, 'compiler.mjs');
  const original = fs.readFileSync(cli, 'utf8');
  const sourceChange = original.replace(
    /^const source = (.+);$/m,
    (_, value) =>
      `const source = ${JSON.stringify(JSON.parse(value) + '\n// different compiler bytes')};`,
  );
  assert.notEqual(sourceChange, original);
  fs.writeFileSync(alternate, sourceChange);
  assert.deepEqual(build(root, ['--bundle'], { cli: alternate }).counts, [0, 3, 3]);
  for (const field of ['phpursVersion', 'pboVersion']) {
    fs.writeFileSync(
      alternate,
      original.replace(
        /^const versions = (.+);$/m,
        (_, value) =>
          `const versions = ${JSON.stringify({ ...JSON.parse(value), [field]: 'changed' })};`,
      ),
    );
    assert.deepEqual(build(root, ['--bundle'], { cli: alternate }).counts, [0, 3, 3]);
  }
});

test('CLI cache: capture survives CoreFn, FFI and executable replacement after the read', (t) => {
  const root = fixture(t);
  const core = fs.readFileSync(path.join(root, 'output/Library/corefn.json'));
  const modified = core.toString().replace('"value":42', '"value":51');
  const first = build(root, ['--bundle'], {
    mutation: {
      afterRead: 'output/Library/corefn.json',
      file: 'output/Library/corefn.json',
      bytes: Buffer.from(modified).toString('base64'),
    },
  });
  assert.equal(first.mutated, true);
  execute(root, '43\n');
  assert.deepEqual(build(root).generated, names);
  execute(root, '52\n');
  const ffi = fs.readFileSync(path.join(root, 'src/Main.php'), 'utf8');
  const replacement = ffi.replace('echo $value', 'echo 99');
  for (const entry of entries(root).filter((entry) => entry.moduleName === 'Main'))
    fs.unlinkSync(entry.file);
  const second = build(root, ['--bundle'], {
    mutation: {
      afterRead: 'src/Main.php',
      file: 'src/Main.php',
      bytes: Buffer.from(replacement).toString('base64'),
    },
  });
  assert.deepEqual(second.counts, [2, 1, 1], 'fresh codegen must use the captured FFI, too');
  execute(root, '52\n');
  assert.deepEqual(build(root).generated, ['Main']);
  execute(root, '99\n');

  const executable = path.join(root, 'compiler.mjs');
  const original = fs.readFileSync(cli, 'utf8');
  fs.writeFileSync(executable, original);
  const other = original.replace(
    /^const versions = (.+);$/m,
    (_, value) =>
      `const versions = ${JSON.stringify({ ...JSON.parse(value), phpursVersion: 'replaced-on-disk' })};`,
  );
  const replaced = build(root, ['--bundle'], {
    cli: executable,
    mutation: {
      afterRead: 'output/Library/corefn.json',
      file: executable,
      bytes: Buffer.from(other).toString('base64'),
    },
  });
  assert.deepEqual(replaced.counts, [3, 0, 0], 'loaded compiler identity stays fixed');
  assert.deepEqual(build(root, ['--bundle'], { cli: executable }).counts, [0, 3, 3]);
});

test('CLI cache: missing/corrupt entries and unavailable storage use normal codegen', (t) => {
  const root = fixture(t);
  build(root);
  const byModule = new Map(entries(root).map((entry) => [entry.moduleName, entry.file]));
  fs.unlinkSync(byModule.get('Library'));
  fs.writeFileSync(byModule.get('Main'), 'damaged');
  const repaired = build(root);
  assert.deepEqual(repaired.generated, ['Library', 'Main']);
  assert.deepEqual(repaired.counts, [1, 2, 2]);
  matchesUncached(root);
  const directory = path.join(root, 'output/.phpurs-cache');
  fs.rmSync(directory, { recursive: true });
  fs.writeFileSync(directory, 'not a directory');
  assert.deepEqual(build(root).counts, [0, 3, 0]);
  execute(root);
});

test('CLI cache: graph changes invalidate keys; duplicate names and cycles disable the whole plan', (t) => {
  const root = fixture(t);
  build(root);
  writeMain(root, 'Extra', 'extra\n');
  assert.equal(build(root).generated.length, 4);
  fs.rmSync(path.join(root, 'output/Extra'), { recursive: true });
  assert.deepEqual(
    build(root).counts,
    [3, 0, 0],
    'returning to the original graph can reuse its complete plan',
  );
  write(
    root,
    'output/Duplicate/corefn.json',
    fs.readFileSync(path.join(root, 'output/Library/corefn.json')),
  );
  const duplicate = build(root);
  assert.match(duplicate.stderr, /cache disabled: Incomplete or duplicate/);
  assert.deepEqual(duplicate.generated, names);
  fs.rmSync(path.join(root, 'output/Duplicate'), { recursive: true });
  const cycleA = corefn('CycleA', ['CycleB'], [], ['main']);
  cycleA.foreignAnnotations.main = { type: 4 };
  write(root, 'output/CycleA/corefn.json', JSON.stringify(cycleA));
  write(root, 'src/CycleA.php', '<?php\n$exports["main"] = function() { echo "cycle\\n"; };\n');
  write(root, 'output/CycleB/corefn.json', JSON.stringify(corefn('CycleB', ['CycleA'])));
  const cycle = build(root);
  assert.match(cycle.stderr, /cache disabled: Cache dependency/);
  assert.equal(cycle.generated.length, 5);
});
