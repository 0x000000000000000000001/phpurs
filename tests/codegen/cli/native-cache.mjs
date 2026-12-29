// Native v2 sectioned binary cache wire round-trips, hash canonicality,
// corruption recovery, output repair, and early-cutoff integration tests.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import * as Analysis from '../../../output/PureScript.Backend.Optimizer.Analysis/index.js';
import * as CoreFn from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import * as Semantics from '../../../output/PureScript.Backend.Optimizer.Semantics/index.js';
import * as Syntax from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as DataMap from '../../../output/Data.Map.Internal/index.js';
import * as DataMaybe from '../../../output/Data.Maybe/index.js';
import * as DataTuple from '../../../output/Data.Tuple/index.js';
import * as CacheBin from '../../../output/Phpurs.Build.CacheBin/index.js';
import * as CacheWire from '../../../output/Phpurs.Build.CacheWire/index.js';
import { write } from '../fixtures/cache-inputs.mjs';
import { execute, fixture, names, old, output } from '../fixtures/cache-cli-driver.mjs';
import { runPhp, temporaryRoot } from '../fixtures/cli.mjs';

const repoRoot = fileURLToPath(new URL('../../..', import.meta.url));
const nativeBin = path.join(repoRoot, 'bin', 'phpurs-native');

function makeRichExprType(variant = 'shared') {
  const leaf = CoreFn.ADT.create('Data.Maybe.Maybe')(['Data', 'Maybe', 'Maybe'])([
    CoreFn.Int.value,
  ]);
  const leaf2 =
    variant === 'shared'
      ? leaf
      : CoreFn.ADT.create('Data.Maybe.Maybe')(['Data', 'Maybe', 'Maybe'])([CoreFn.Int.value]);
  const row = CoreFn.Row.create([
    DataTuple.Tuple.create('a')(leaf),
    DataTuple.Tuple.create('b')(leaf2),
    DataTuple.Tuple.create('c')(CoreFn.Array.create(CoreFn.TypeLevelString.create('sym'))),
  ])(DataMaybe.Just.create(CoreFn.TypeVar.create('r')));
  const rec = CoreFn.Record.create(row);
  return CoreFn.ForAll.create(['r'])(
    CoreFn.ConstrainedType.create([
      DataTuple.Tuple.create(['Data', 'Eq', 'Eq'])([CoreFn.TypeVar.create('r')]),
    ])(
      CoreFn.Func.create([
        rec,
        CoreFn.TypeApp.create(CoreFn.TypeVar.create('f'))([CoreFn.String.value, CoreFn.Char.value]),
        CoreFn.Boolean.value,
        CoreFn.Number.value,
        CoreFn.Unit.value,
        CoreFn.Any.value,
      ])(rec),
    ),
  );
}

function makeRichNeutralExpr(ty) {
  const qi = CoreFn.Qualified.create(DataMaybe.Just.create('Data.Foo'))('bar');
  const undef = Syntax.PrimUndefined.value;
  const lit = (l) => Syntax.Lit.create(l);
  const items = [
    Syntax.Var.create(qi),
    Syntax.Local.create(DataMaybe.Just.create('x'))(3),
    lit(CoreFn.LitInt.create(-42)),
    lit(CoreFn.LitNumber.create(-0.0)),
    lit(CoreFn.LitNumber.create(Number.NaN)),
    lit(CoreFn.LitNumber.create(Number.POSITIVE_INFINITY)),
    lit(CoreFn.LitString.create('hello \u00e9 \u2603')),
    lit(CoreFn.LitChar.create('z')),
    lit(CoreFn.LitBoolean.create(true)),
    lit(CoreFn.LitRecord.create([CoreFn.Prop.create('k')(undef)])),
    Syntax.TypeApp.create(undef)(ty),
    Syntax.Typed.create(ty)(
      Syntax.PrimOp.create(
        Syntax.Op2.create(Syntax.OpIntNum.create(Syntax.OpAdd.value))(lit(CoreFn.LitInt.create(1)))(
          lit(CoreFn.LitInt.create(2)),
        ),
      ),
    ),
    Syntax.PrimOp.create(Syntax.Op1.create(Syntax.OpIsTag.create(qi))(undef)),
    Syntax.PrimEffect.create(Syntax.EffectRefWrite.create(undef)(undef)),
    Syntax.Accessor.create(undef)(
      Syntax.GetCtorField.create(qi)(CoreFn.SumType.value)('Maybe')('Just')('value0')(0),
    ),
    Syntax.CtorSaturated.create(qi)(CoreFn.ProductType.value)('Tuple')('Tuple')([
      DataTuple.Tuple.create('value0')(undef),
    ]),
    Syntax.CtorDef.create(CoreFn.SumType.value)('Maybe')('Just')(['value0']),
    Syntax.Let.create(DataMaybe.Just.create('v'))(7)(undef)(
      Syntax.EffectBind.create(DataMaybe.Nothing.value)(8)(Syntax.EffectPure.create(undef))(
        Syntax.EffectDefer.create(Syntax.Fail.create('boom')),
      ),
    ),
    Syntax.Branch.create([Syntax.Pair.create(lit(CoreFn.LitBoolean.create(true)))(undef)])(undef),
  ];
  return Syntax.UncurriedApp.create(
    Syntax.Abs.create([DataTuple.Tuple.create(DataMaybe.Just.create('p'))(0)])(
      lit(CoreFn.LitArray.create(items)),
    ),
  )([undef]);
}

function makeRichImpls(variant = 'shared') {
  const ty = makeRichExprType(variant);
  const expr = makeRichNeutralExpr(ty);
  const qi = CoreFn.Qualified.create(DataMaybe.Just.create('Test.Wire'))('fn');
  const qi2 = CoreFn.Qualified.create(DataMaybe.Just.create('Test.Wire'))('recFn');
  const analysis = {
    usages: DataMap.empty,
    size: 19,
    complexity: Analysis.KnownSize.value,
    args: [
      {
        total: 2,
        captured: Analysis.CaptureClosure.value,
        arities: DataMap.empty,
        call: 1,
        access: 0,
        case: 0,
        update: 0,
      },
    ],
    rewrite: true,
    deps: DataMap.empty,
    result: Analysis.KnownNeutral.value,
    externs: false,
  };
  const analysis2 = { ...analysis, size: 7 };
  const externImpl = Semantics.ExternExpr.create([qi])(expr);
  const externImpl2 = Semantics.ExternExpr.create([qi2])(
    Syntax.Typed.create(ty)(Syntax.PrimUndefined.value),
  );
  return DataMap.insert(CoreFn.ordQualified(CoreFn.ordIdent))(qi2)(
    DataTuple.Tuple.create(analysis2)(externImpl2),
  )(DataMap.singleton(qi)(DataTuple.Tuple.create(analysis)(externImpl)));
}

test('CacheWire: round-trip NeutralExpr, ExprType DAG, -0.0/NaN, CachedMeta and CachedPhp', () => {
  const impls = makeRichImpls('shared');
  const bytes = CacheWire.encodeImpls(impls)();
  assert.equal(CacheBin.binBytesOk(bytes), true);
  const decoded = CacheWire.decodeImpls(bytes)();
  assert.ok(decoded instanceof DataMaybe.Just, 'decodeImpls should succeed');
  // Re-encode decoded value and verify exact byte identity (including -0.0 / NaN bit patterns).
  const reencoded = CacheWire.encodeImpls(decoded.value0)();
  assert.ok(bytes.data.equals(reencoded.data), 're-encoded impls must be byte-identical');

  // Verify truncated / corrupted bytes fail cleanly to Nothing.
  const truncated = { ok: true, data: bytes.data.subarray(0, bytes.data.length - 5) };
  assert.ok(CacheWire.decodeImpls(truncated)() instanceof DataMaybe.Nothing);
  const trailing = { ok: true, data: Buffer.concat([bytes.data, Buffer.from([0x00])]) };
  assert.ok(CacheWire.decodeImpls(trailing)() instanceof DataMaybe.Nothing);

  // Verify pointer-independent canonical hashing for shared vs unshared equal ExprTypes,
  // and exact parity between single-pass encodeAndHashImpls and separate encodeImpls/hashImplementations.
  const hShared = CacheWire.hashImplementations(makeRichImpls('shared'))();
  const hUnshared = CacheWire.hashImplementations(makeRichImpls('unshared'))();
  assert.deepEqual(hShared, hUnshared);
  assert.equal(hShared.length, 2);
  assert.match(hShared[0].hash, /^[0-9a-f]{64}$/);
  assert.match(hShared[1].hash, /^[0-9a-f]{64}$/);
  const dualShared = CacheWire.encodeAndHashImpls(impls)();
  const dualUnshared = CacheWire.encodeAndHashImpls(makeRichImpls('unshared'))();
  assert.ok(
    dualShared.bytes.data.equals(bytes.data),
    'encodeAndHashImpls bytes must match encodeImpls',
  );
  assert.deepEqual(
    dualShared.hashes,
    hShared,
    'encodeAndHashImpls hashes must match hashImplementations',
  );
  assert.deepEqual(
    dualUnshared.hashes,
    hShared,
    'encodeAndHashImpls hashes must be pointer-independent',
  );

  // Verify CachedPhp and CachedMeta round-trips.
  const php = {
    modularPhp: DataMaybe.Just.create('<?php echo 1;\n'),
    bundlePhp: DataMaybe.Nothing.value,
  };
  const phpDecoded = CacheWire.decodePhp(CacheWire.encodePhp(php)())();
  assert.ok(phpDecoded instanceof DataMaybe.Just);
  assert.equal(phpDecoded.value0.modularPhp.value0, '<?php echo 1;\n');
  assert.ok(phpDecoded.value0.bundlePhp instanceof DataMaybe.Nothing);

  const meta = {
    moduleName: 'Test.Wire',
    hasModular: true,
    modularSha: CacheBin.sha256Utf8('<?php echo 1;\n'),
    hasBundle: false,
    directives: DataMap.empty,
    arities: DataMap.singleton('Test_Wire_fn')(2),
    implHashes: hShared,
    readImpls: [{ owner: 'Data.Array', ident: 'length', expectedHash: hShared[0].hash }],
    readDirectives: [{ owner: 'Data.Array', ident: 'length', expected: DataMaybe.Nothing.value }],
    readArities: [
      { owner: 'Data.Array', key: 'Data_Array_length', expected: DataMaybe.Just.create(1) },
    ],
    postPboDeclRefs: DataMap.singleton('fn')([{ mod: 'Data.Array', ident: 'length' }]),
    postPboWhole: false,
    postPboLiveDecls: DataMap.singleton('fn')(undefined),
    postPboExtDecls: DataMap.singleton('fn')(undefined),
  };
  const metaBytes = CacheWire.encodeMeta(meta)();
  const metaDecoded = CacheWire.decodeMeta(metaBytes)();
  assert.ok(metaDecoded instanceof DataMaybe.Just);
  assert.equal(metaDecoded.value0.moduleName, 'Test.Wire');
  assert.equal(metaDecoded.value0.modularSha, meta.modularSha);
  assert.deepEqual(metaDecoded.value0.implHashes, hShared);
  assert.deepEqual(metaDecoded.value0.readImpls, meta.readImpls);
  assert.equal(metaDecoded.value0.postPboWhole, false);
  assert.deepEqual(metaDecoded.value0.postPboDeclRefs, meta.postPboDeclRefs);
});

test('CacheBin: v2 sectioned disk file verifies per-section SHA-256 independently', (t) => {
  const dir = temporaryRoot(t, 'phpurs-cachebin-');
  const key = CacheBin.sha256Utf8('section-test-key');
  const meta = CacheWire.encodePhp({
    modularPhp: DataMaybe.Just.create('meta-payload'),
    bundlePhp: DataMaybe.Nothing.value,
  })();
  const php = CacheWire.encodePhp({
    modularPhp: DataMaybe.Just.create('php-payload'),
    bundlePhp: DataMaybe.Nothing.value,
  })();
  const impl = CacheWire.encodePhp({
    modularPhp: DataMaybe.Just.create('impl-payload'),
    bundlePhp: DataMaybe.Nothing.value,
  })();
  assert.equal(CacheBin.saveCacheFile(dir)(key)('Test.Mod')(meta)(php)(impl)(), true);
  assert.equal(CacheBin.binBytesOk(CacheBin.loadCacheMeta(dir)(key)('Test.Mod')()), true);
  assert.equal(CacheBin.binBytesOk(CacheBin.loadCachePhp(dir)(key)('Test.Mod')()), true);
  assert.equal(CacheBin.binBytesOk(CacheBin.loadCacheImpl(dir)(key)('Test.Mod')()), true);
  // Wrong module name fails header check.
  assert.equal(CacheBin.binBytesOk(CacheBin.loadCacheMeta(dir)(key)('Other.Mod')()), false);

  // Flip a byte inside the impl section (same file size): meta & php still load, impl fails!
  const file = path.join(dir, 'v2', `${key}.bin`);
  const raw = fs.readFileSync(file);
  raw[raw.length - 1] ^= 0xff;
  fs.writeFileSync(file, raw);
  assert.equal(CacheBin.binBytesOk(CacheBin.loadCacheMeta(dir)(key)('Test.Mod')()), true);
  assert.equal(CacheBin.binBytesOk(CacheBin.loadCachePhp(dir)(key)('Test.Mod')()), true);
  assert.equal(CacheBin.binBytesOk(CacheBin.loadCacheImpl(dir)(key)('Test.Mod')()), false);
});

function buildNative(root, args = [], extraEnv = {}) {
  const res = spawnSync(nativeBin, ['--from-corefn', '--verbose', ...args], {
    cwd: root,
    encoding: 'utf8',
    timeout: 30000,
    env: { ...process.env, ...extraEnv },
  });
  assert.equal(res.status, 0, (res.error || '') + res.stdout + res.stderr);
  const stats = res.stderr.match(/cache: (\d+) hits, (\d+) misses, (\d+) stores/);
  return {
    generated: [...res.stdout.matchAll(/Generating PHP code for (\S+)/g)].map((m) => m[1]),
    counts: stats ? stats.slice(1).map(Number) : null,
    stdout: res.stdout,
    stderr: res.stderr,
  };
}

function v2Entries(root) {
  const dir = path.join(root, 'output/.phpurs-cache/v2');
  return fs.readdirSync(dir).map((file) => {
    const full = path.join(dir, file);
    const bytes = fs.readFileSync(full);
    const nameLen = bytes.readUInt32LE(16 + 64);
    const name = bytes.toString('utf8', 16 + 64 + 4, 16 + 64 + 4 + nameLen);
    const off = 16 + 64 + 4 + nameLen;
    const metaLen = bytes.readUInt32LE(off);
    const phpLen = bytes.readUInt32LE(off + 4);
    const implLen = bytes.readUInt32LE(off + 8);
    const headerLen = off + 12 + 96;
    return { file: full, name, headerLen, metaLen, phpLen, implLen };
  });
}

function assertMatchesUncachedNative(root, args) {
  const cached = output(root);
  const uncachedDir = path.join(root, 'output-uncached');
  fs.cpSync(path.join(root, 'output'), uncachedDir, {
    recursive: true,
    filter: (src) =>
      !src.includes('.phpurs-cache') && !src.endsWith('.php') && !src.endsWith('.json'),
  });
  for (const mod of names) {
    fs.mkdirSync(path.join(uncachedDir, mod), { recursive: true });
    fs.copyFileSync(
      path.join(root, 'output', mod, 'corefn.json'),
      path.join(uncachedDir, mod, 'corefn.json'),
    );
  }
  const res = buildNative(root, [...args, '--output', uncachedDir, '--no-cache']);
  assert.equal(res.counts, null);
  const fresh = output(root, 'output-uncached');
  assert.deepEqual(Object.keys(fresh), Object.keys(cached));
  for (const file of Object.keys(cached)) {
    assert.ok(fresh[file].equals(cached[file]), `native cached vs uncached mismatch: ${file}`);
  }
}

test(
  'Native Go v2 cache: cold/hot/repair/modes and byte-exact parity with --no-cache',
  { skip: !fs.existsSync(nativeBin) },
  (t) => {
    for (const args of [[], ['--bundle'], ['--bundle-only'], ['--dev']]) {
      const root = fixture(t, 'phpurs-native-v2-');
      const cold = buildNative(root, args);
      assert.deepEqual(cold.counts, [0, 3, 3]);
      assert.deepEqual(cold.generated, names);
      const expected = output(root);

      // Hot rebuild preserves PHP mtimes and hits all 3 modules.
      for (const file of Object.keys(expected).filter((f) => f.endsWith('.php'))) {
        fs.utimesSync(path.join(root, 'output', file), old, old);
      }
      const hot = buildNative(root, args);
      assert.deepEqual(hot.counts, [3, 0, 0]);
      assert.deepEqual(hot.generated, []);
      for (const file of Object.keys(expected).filter((f) => f.endsWith('.php'))) {
        assert.equal(fs.statSync(path.join(root, 'output', file)).mtimeMs, old.getTime());
      }

      // Delete and corrupt PHP outputs: hot rebuild repairs byte-identically.
      const phpFiles = Object.keys(expected).filter((f) => f.endsWith('.php'));
      fs.unlinkSync(path.join(root, 'output', phpFiles[0]));
      write(root, 'output/' + phpFiles.at(-1), '<?php // tampered');
      const repaired = buildNative(root, args);
      assert.deepEqual(repaired.counts, [3, 0, 0]);
      assert.deepEqual(output(root), expected);
      execute(root);
      assertMatchesUncachedNative(root, args);
    }
  },
);

test(
  'Native Go v2 cache: self-heals corrupt meta, php, and impl sections',
  { skip: !fs.existsSync(nativeBin) },
  (t) => {
    const root = fixture(t, 'phpurs-native-corrupt-');
    const cold = buildNative(root, []);
    assert.deepEqual(cold.counts, [0, 3, 3]);
    const expected = output(root);

    // 0. Corrupt consolidated meta-index-v5.bin -> falls back transparently to v2/*.bin!
    const metaIdxPath = path.join(root, 'output/.phpurs-cache/meta-index-v5.bin');
    assert.equal(fs.existsSync(metaIdxPath), true);
    const idxBytes = fs.readFileSync(metaIdxPath);
    idxBytes[idxBytes.length - 1] ^= 0xff;
    fs.writeFileSync(metaIdxPath, idxBytes);
    const r0 = buildNative(root, []);
    assert.deepEqual(r0.counts, [3, 0, 0]);
    assert.deepEqual(output(root), expected);

    // 1. Remove meta-index-v5.bin and corrupt meta section of Consumer -> Consumer misses cleanly & rebuilds.
    fs.rmSync(metaIdxPath, { force: true });
    const e1 = v2Entries(root).find((e) => e.name === 'Consumer');
    const b1 = fs.readFileSync(e1.file);
    b1[e1.headerLen] ^= 0xff;
    fs.writeFileSync(e1.file, b1);
    const r1 = buildNative(root, []);
    assert.deepEqual(r1.counts, [2, 1, 1]);
    assert.deepEqual(output(root), expected);

    // 2. Corrupt php section of Library (same file size!) + delete Library/index.php ->
    //    loadCachedPhpOrFail detects SHA-256 mismatch, deletes corrupt file, retries & heals!
    const e2 = v2Entries(root).find((e) => e.name === 'Library');
    const b2 = fs.readFileSync(e2.file);
    b2[e2.headerLen + e2.metaLen] ^= 0xff;
    fs.writeFileSync(e2.file, b2);
    fs.unlinkSync(path.join(root, 'output/Library/index.php'));
    const r2 = buildNative(root, []);
    assert.deepEqual(r2.counts, [2, 1, 1]);
    assert.deepEqual(output(root), expected);

    // 3. Corrupt impl section of Library (same file size!) + touch Consumer CoreFn ->
    //    Consumer misses and reads Library's impl -> loadCachedImpls detects SHA-256 mismatch,
    //    deletes corrupt entry, retries & rebuilds Library + Consumer cleanly!
    const e3 = v2Entries(root).find((e) => e.name === 'Library');
    const b3 = fs.readFileSync(e3.file);
    b3[e3.headerLen + e3.metaLen + e3.phpLen] ^= 0xff;
    fs.writeFileSync(e3.file, b3);
    const consumerJsonPath = path.join(root, 'output/Consumer/corefn.json');
    const consumerJson = fs.readFileSync(consumerJsonPath, 'utf8');
    fs.writeFileSync(consumerJsonPath, consumerJson + ' ');
    const r3 = buildNative(root, []);
    assert.deepEqual(r3.counts, [1, 2, 2]);
    execute(root);
  },
);

test(
  'Native Go v2 cache: early cutoff vs true invalidation on upstream change',
  { skip: !fs.existsSync(nativeBin) },
  (t) => {
    const root = fixture(t, 'phpurs-native-cutoff-');
    assert.deepEqual(buildNative(root, []).counts, [0, 3, 3]);
    execute(root, '43\n');

    // 1. Add an unused whitespace/comment to Library CoreFn: Library misses, Consumer & Main
    //    validate via early cutoff (0 rebuild of Consumer/Main!).
    const libJsonPath = path.join(root, 'output/Library/corefn.json');
    const libOrig = fs.readFileSync(libJsonPath, 'utf8');
    fs.writeFileSync(libJsonPath, libOrig + '\n');
    const cutoff = buildNative(root, []);
    assert.deepEqual(cutoff.counts, [2, 1, 1]);
    assert.deepEqual(cutoff.generated, ['Library']);
    execute(root, '43\n');

    // 2. Change Library's constant value (42 -> 99) which Consumer inlines -> Consumer rebuilds
    //    and program prints 100!
    const libMod = JSON.parse(libOrig);
    let changed = false;
    for (const decl of libMod.decls) {
      if (decl.identifier === 'constant') {
        decl.expression.value.value = 99;
        changed = true;
      }
    }
    assert.equal(changed, true);
    fs.writeFileSync(libJsonPath, JSON.stringify(libMod));
    const inval = buildNative(root, []);
    assert.ok(inval.generated.includes('Library'));
    assert.ok(inval.generated.includes('Consumer'));
    execute(root, '100\n');
  },
);

test(
  'Native Go lazy frontend: fastScope + StubCache + on-demand prepareFresh',
  { skip: !fs.existsSync(nativeBin) },
  (t) => {
    const root = temporaryRoot(t, 'phpurs-native-lazy-');
    write(
      root,
      'spago.yaml',
      ['package:', '  name: lazy-demo', '  dependencies: []', 'workspace: {}'].join('\n') + '\n',
    );
    write(
      root,
      'spago.lock',
      JSON.stringify({
        workspace: {
          packages: {
            'lazy-demo': {
              path: '.',
              core: { dependencies: [] },
              test: { dependencies: [] },
            },
          },
        },
        packages: {},
      }),
    );
    write(
      root,
      'src/Base.purs',
      [
        'module Base (baseVal, unusedVal) where',
        'baseVal :: Int',
        'baseVal = 40',
        'unusedVal :: Int',
        'unusedVal = 1',
      ].join('\n') + '\n',
    );
    write(
      root,
      'src/Mid.purs',
      [
        'module Mid (midVal) where',
        'import Base (baseVal)',
        'midVal :: Int',
        'midVal = baseVal',
      ].join('\n') + '\n',
    );
    write(
      root,
      'src/Main.purs',
      [
        'module Main (Eff, main) where',
        'import Mid (midVal)',
        'foreign import data Eff :: Type -> Type',
        'foreign import showInt :: Int -> Eff Int',
        'main :: Eff Int',
        'main = showInt midVal',
      ].join('\n') + '\n',
    );
    write(
      root,
      'src/Main.php',
      '<?php\n$exports["showInt"] = function ($n) { return function () use ($n) { echo $n . "\\n"; }; };\n',
    );

    const run = (extra = []) => {
      const res = spawnSync(nativeBin, ['--spago', '--main', 'Main', '--verbose', ...extra], {
        cwd: root,
        encoding: 'utf8',
        timeout: 30000,
      });
      assert.equal(res.status, 0, (res.error || '') + res.stdout + res.stderr);
      const stats = res.stderr.match(/cache: (\d+) hits, (\d+) misses, (\d+) stores/);
      return {
        counts: stats ? stats.slice(1).map(Number) : null,
        generated: [...res.stdout.matchAll(/Generating PHP code for (\S+)/g)].map((m) => m[1]),
        stderr: res.stderr,
      };
    };

    // 1. Cold build populates .mu-cache, spago-fast-v1.json, phpurs-stubs-v2.bin, and .phpurs-cache/v2.
    assert.deepEqual(run().counts, [0, 3, 3]);
    assert.equal(fs.existsSync(path.join(root, 'output/.mu-cache/spago-fast-v1.json')), true);
    assert.equal(fs.existsSync(path.join(root, 'output/.mu-cache/phpurs-stubs-v2.bin')), true);
    execute(root, '40\n');

    // 2. Warm unchanged build hits fastScope + StubCache + v2 cache (3 hits, 0 misses).
    assert.deepEqual(run().counts, [3, 0, 0]);
    execute(root, '40\n');

    // 3. Edit Base's unusedVal -> Base misses, Mid & Main cut off via lazy placeholders.
    write(
      root,
      'src/Base.purs',
      [
        'module Base (baseVal, unusedVal) where',
        'baseVal :: Int',
        'baseVal = 40',
        'unusedVal :: Int',
        'unusedVal = 2',
      ].join('\n') + '\n',
    );
    const cutoff = run();
    assert.deepEqual(cutoff.counts, [2, 1, 1]);
    assert.deepEqual(cutoff.generated, ['Base']);
    execute(root, '40\n');

    // 4. Edit Base's baseVal (40 -> 77) -> Mid & Main were lazy placeholders and MUST
    //    materialize on demand via prepareFresh and emit 77!
    write(
      root,
      'src/Base.purs',
      [
        'module Base (baseVal, unusedVal) where',
        'baseVal :: Int',
        'baseVal = 77',
        'unusedVal :: Int',
        'unusedVal = 2',
      ].join('\n') + '\n',
    );
    const mat = run();
    assert.ok(mat.generated.includes('Base'));
    assert.ok(mat.generated.includes('Mid'));
    execute(root, '77\n');
  },
);

test(
  'Native StubCache v2 + Purlog.Demand: warm Release edit, --main switch, and PHPURS_NO_PURLOG=1 toggle',
  { skip: !fs.existsSync(nativeBin) },
  (t) => {
    const root = temporaryRoot(t, 'phpurs-native-purlog-v2-');
    write(
      root,
      'spago.yaml',
      ['package:', '  name: purlog-v2-demo', '  dependencies: []', 'workspace: {}'].join('\n') +
        '\n',
    );
    write(
      root,
      'spago.lock',
      JSON.stringify({
        workspace: {
          packages: {
            'purlog-v2-demo': {
              path: '.',
              core: { dependencies: [] },
              test: { dependencies: [] },
            },
          },
        },
        packages: {},
      }),
    );
    write(
      root,
      'src/Unused.purs',
      ['module Unused (deadVal) where', 'deadVal :: Int', 'deadVal = 999'].join('\n') + '\n',
    );
    write(
      root,
      'src/Lib.purs',
      [
        'module Lib (aVal, bVal, unusedVal) where',
        'aVal :: Int',
        'aVal = 11',
        'bVal :: Int',
        'bVal = 22',
        'unusedVal :: Int',
        'unusedVal = 1',
      ].join('\n') + '\n',
    );
    write(
      root,
      'src/MainA.purs',
      [
        'module MainA (Eff, main) where',
        'import Lib (aVal)',
        'import Unused as Unused',
        'foreign import data Eff :: Type -> Type',
        'foreign import showInt :: Int -> Eff Int',
        'main :: Eff Int',
        'main = showInt aVal',
      ].join('\n') + '\n',
    );
    write(
      root,
      'src/MainA.php',
      '<?php\n$exports["showInt"] = function ($n) { return function () use ($n) { echo $n . "\\n"; }; };\n',
    );
    write(
      root,
      'src/MainB.purs',
      [
        'module MainB (Eff, main) where',
        'import Lib (bVal)',
        'foreign import data Eff :: Type -> Type',
        'foreign import showInt :: Int -> Eff Int',
        'main :: Eff Int',
        'main = showInt bVal',
      ].join('\n') + '\n',
    );
    write(
      root,
      'src/MainB.php',
      '<?php\n$exports["showInt"] = function ($n) { return function () use ($n) { echo $n . "\\n"; }; };\n',
    );

    const run = (mainMod, extra = [], envExtra = {}) => {
      const env = { ...process.env, ...envExtra };
      if (envExtra.PHPURS_NO_PURLOG === undefined) delete env.PHPURS_NO_PURLOG;
      const res = spawnSync(nativeBin, ['--spago', '--main', mainMod, '--verbose', ...extra], {
        cwd: root,
        encoding: 'utf8',
        timeout: 30000,
        env,
      });
      assert.equal(res.status, 0, (res.error || '') + res.stdout + res.stderr);
      const stats = res.stderr.match(/cache: (\d+) hits, (\d+) misses, (\d+) stores/);
      return {
        counts: stats ? stats.slice(1).map(Number) : null,
        generated: [...res.stdout.matchAll(/Generating PHP code for (\S+)/g)].map((m) => m[1]),
        stderr: res.stderr,
      };
    };

    const runEntry = (mainMod, expected, outDir = 'output') => {
      const php = runPhp(root, path.join(root, outDir, mainMod, 'main.mod.php'));
      assert.equal(php.status, 0, php.stdout + php.stderr);
      assert.equal(php.stdout, expected);
      assert.equal(php.stderr, '');
    };

    // 1. Cold Release build for MainA: Unused is pruned by Purlog.Demand (only Lib + MainA compiled).
    const coldA = run('MainA');
    assert.deepEqual(coldA.counts, [0, 2, 2]);
    assert.match(coldA.stderr, /purlog demand:/);
    assert.equal(fs.existsSync(path.join(root, 'output/.mu-cache/phpurs-stubs-v2.bin')), true);
    assert.equal(fs.existsSync(path.join(root, 'output/Unused/index.php')), false);
    runEntry('MainA', '11\n');

    // 2. Warm unchanged Release build for MainA: 2 hits, 0 misses via StubCache v2.
    assert.deepEqual(run('MainA').counts, [2, 0, 0]);
    runEntry('MainA', '11\n');

    // 3. Edit Lib.unusedVal -> Lib misses, MainA cuts off via lazy placeholder.
    write(
      root,
      'src/Lib.purs',
      [
        'module Lib (aVal, bVal, unusedVal) where',
        'aVal :: Int',
        'aVal = 11',
        'bVal :: Int',
        'bVal = 22',
        'unusedVal :: Int',
        'unusedVal = 2',
      ].join('\n') + '\n',
    );
    const editUnused = run('MainA');
    assert.deepEqual(editUnused.counts, [1, 1, 1]);
    assert.deepEqual(editUnused.generated, ['Lib']);
    runEntry('MainA', '11\n');

    // 4. Switch --main MainB on the same warm output dir -> Lib demand hash changes cleanly.
    const warmB = run('MainB');
    assert.deepEqual(warmB.counts, [0, 2, 2]);
    runEntry('MainB', '22\n');
    run('MainB', ['--no-cache', '--output', 'output-ref-b']);
    assert.equal(
      fs.readFileSync(path.join(root, 'output/Lib/index.php'), 'utf8'),
      fs.readFileSync(path.join(root, 'output-ref-b/Lib/index.php'), 'utf8'),
    );
    assert.equal(
      fs.readFileSync(path.join(root, 'output/MainB/main.mod.php'), 'utf8'),
      fs.readFileSync(path.join(root, 'output-ref-b/MainB/main.mod.php'), 'utf8'),
    );

    // 5. Toggle PHPURS_NO_PURLOG=1 on MainA -> Unused is emitted and cache stays disjoint.
    const noPurlog = run('MainA', [], { PHPURS_NO_PURLOG: '1' });
    assert.deepEqual(noPurlog.counts, [0, 3, 3]);
    assert.equal(fs.existsSync(path.join(root, 'output/Unused/index.php')), true);
    runEntry('MainA', '11\n');

    // 6. Toggle back to Purlog ON for MainA -> hits prior MainA cache entries, restores exact PHP.
    const backOn = run('MainA');
    assert.deepEqual(backOn.counts, [2, 0, 0]);
    assert.equal(fs.existsSync(path.join(root, 'output/Unused/index.php')), false);
    runEntry('MainA', '11\n');
    run('MainA', ['--no-cache', '--output', 'output-ref-a']);
    assert.equal(
      fs.readFileSync(path.join(root, 'output/Lib/index.php'), 'utf8'),
      fs.readFileSync(path.join(root, 'output-ref-a/Lib/index.php'), 'utf8'),
    );
    assert.equal(
      fs.readFileSync(path.join(root, 'output/MainA/main.mod.php'), 'utf8'),
      fs.readFileSync(path.join(root, 'output-ref-a/MainA/main.mod.php'), 'utf8'),
    );
  },
);
