// Regression tests for Phpurs.Printer.File unused require_once pruning,
// deduplication, self-import exclusion, and module reference detection.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  isModuleReferenced,
  printPhpFile,
  stripRequireHeader,
} from '../../../output/Phpurs.Printer.File/index.js';
import {
  buildModuleScanIndex,
  scanReferencedModules,
} from '../../../output/Phpurs.Printer.ModuleScan/index.js';
import * as DataArray from '../../../output/Data.Array/index.js';
import * as DataSet from '../../../output/Data.Set/index.js';
import {
  v,
  ret,
  newObj,
  globalVar,
  namedCall,
  privFn,
  emptyMap,
  makePhpFile,
} from '../fixtures/php-ast-builders.mjs';

test('Printer.File: prunes unused require_once imports and deduplicates referenced ones', () => {
  const decl = privFn(
    'use_some',
    ['x'],
    [
      ret(
        newObj('\\Data\\Maybe\\Data_Maybe_Just', [
          namedCall('\\Data\\Array\\helper', [globalVar(['Custom', 'Util'], 'val'), v('x')]),
        ]),
      ),
    ],
  );
  const file = makePhpFile(['App', 'Main'], [decl], {
    imports: [
      ['Prim'],
      ['Prim', 'Row'],
      ['App', 'Main'],
      ['Prelude'],
      ['Data', 'Semiring'],
      ['Data', 'Maybe'],
      ['Data', 'Maybe'],
      ['Data', 'Array'],
      ['Custom', 'Util'],
      ['Unused', 'Dead'],
      ['Ffi', 'Ref'],
    ],
  });

  const ffiCode = "// FFI using \\Ffi\\Ref\\bar()\n$exports['k'] = \\Ffi\\Ref\\bar();";
  const php = printPhpFile(false)(ffiCode)(emptyMap)(file);

  assert.match(php, /require_once __DIR__ \. '\/\.\.\/Data\.Maybe\/index\.php';/);
  assert.match(php, /require_once __DIR__ \. '\/\.\.\/Data\.Array\/index\.php';/);
  assert.match(php, /require_once __DIR__ \. '\/\.\.\/Custom\.Util\/index\.php';/);
  assert.match(php, /require_once __DIR__ \. '\/\.\.\/Ffi\.Ref\/index\.php';/);
  assert.equal(
    (php.match(/Data\.Maybe\/index\.php/g) || []).length,
    1,
    'duplicate Data.Maybe import deduplicated',
  );
  assert.doesNotMatch(php, /require_once.*Prelude\/index\.php/, 'unused Prelude pruned');
  assert.doesNotMatch(php, /require_once.*Data\.Semiring\/index\.php/, 'unused Semiring pruned');
  assert.doesNotMatch(php, /require_once.*Unused\.Dead\/index\.php/, 'unused Dead pruned');
  assert.doesNotMatch(php, /require_once.*App\.Main\/index\.php/, 'self import excluded');
  assert.doesNotMatch(php, /require_once.*Prim/, 'Prim modules excluded');

  const stripped = stripRequireHeader(php);
  assert.equal(isModuleReferenced(['Data', 'Maybe'])(stripped), true);
  assert.equal(isModuleReferenced(['Custom', 'Util'])(stripped), true);
  assert.equal(isModuleReferenced(['Ffi', 'Ref'])(stripped), true);
  assert.equal(isModuleReferenced(['Unused', 'Dead'])(stripped), false);
  assert.equal(isModuleReferenced(['App', 'Main'])(stripped), false);
});

test('Printer.ModuleScan: single-pass index matches namespace, escaped-namespace, and global refs', () => {
  const mods = [
    'App.Main',
    'Custom.Util',
    'Data',
    'Data.Array',
    'Data.Array.ST',
    'Data.Maybe',
    'Effect',
    'Ffi.Ref',
    'My_Mod.Sub',
    'Solo',
    'Unused.Dead',
  ];
  const index = buildModuleScanIndex(mods);
  const body = [
    '<?php',
    "$x = new \\Data\\Maybe\\Data_Maybe_Just($GLOBALS['Custom_Util_val']);",
    '$y = \\Data\\Array\\ST\\majData_majArray_majST_new();',
    "$cls = '\\\\Ffi\\\\Ref\\\\Box';",
    "$s = $GLOBALS['Solo_value'] + $GLOBALS['My_Mod_Sub_item'];",
    '$e = \\Effect\\majEffect_pure(1);',
    '$noise = phpurs_curry(array_map($foo_bar_baz, $unused_dead_x));',
  ].join('\n');

  const found = DataArray.fromFoldable(DataSet.foldableSet)(scanReferencedModules(index)(body));
  const expected = [
    'Custom.Util',
    'Data',
    'Data.Array',
    'Data.Array.ST',
    'Data.Maybe',
    'Effect',
    'Ffi.Ref',
    'My_Mod.Sub',
    'Solo',
  ];
  assert.deepEqual(found.sort(), expected);
  for (const mod of mods) {
    assert.equal(
      found.includes(mod),
      isModuleReferenced(mod.split('.'))(body),
      `parity with isModuleReferenced for ${mod}`,
    );
  }
});
