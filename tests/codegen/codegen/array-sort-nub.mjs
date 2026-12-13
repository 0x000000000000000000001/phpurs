// Regression tests for ArrayLoops.Sort and ArrayLoops.Nub:
// - sortWith stability and nub numeric-string key parity
// - direct Data.Array.sort / sortBy (\sort, \rsort, COW immutability, Number refusal)
// - \SORT_REGULAR for Int and sortBy key projections (asc and desc).
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  v,
  loc,
  lit,
  app,
  uapp,
  abs,
  branch,
  fail,
  isTag,
  nonRec,
  prop,
  ordCtor,
  ordImpl,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('ArrayLoops.Sort & Nub: sortWith stability and nub numeric-string keys', () => {
  const sortRec = abs(
    [0],
    app(v('sortWith', 'Data.Array'), [
      v('ordInt', 'Data.Ord'),
      abs([1], prop(loc(1), 'k')),
      loc(0),
    ]),
  );
  const nubStr = abs([0], app(v('nub', 'Data.Array'), [v('ordString', 'Data.Ord'), loc(0)]));

  const php = render([nonRec('sortRec', sortRec), nonRec('nubStr', nubStr)]);
  assert.match(php, /\\array_multisort/, 'sortWith ordInt lowers to stable array_multisort');

  runPhpWithStubs(
    php,
    `
$recs = [(object)['k'=>2,'id'=>'a'], (object)['k'=>1,'id'=>'b'], (object)['k'=>2,'id'=>'c']];
$sorted = \\Demo\\majDemo_sortmajRec($recs);
if ([$sorted[0]->id, $sorted[1]->id, $sorted[2]->id] !== ['b', 'a', 'c']) throw new \\Exception('sortWith stability');
if (\\Demo\\majDemo_nubmajStr(['01', '1', '01', 'a', '1', 'b']) !== ['01', '1', 'a', 'b']) throw new \\Exception('nub numeric string keys');
`,
  );
});

test('ArrayLoops.Sort: lowers Data.Array.sort and sortBy (asc/desc) with COW immutability and Number refusal', () => {
  const sortInts = abs([0], app(v('sort', 'Data.Array'), [v('ordInt', 'Data.Ord'), loc(0)]));
  const sortStrs = abs(
    [0],
    app(v('sortBy', 'Data.Array'), [
      app(v('ordStringImpl', 'Data.Ord'), [ordCtor('LT'), ordCtor('EQ'), ordCtor('GT')]),
      loc(0),
    ]),
  );
  const sortDescInts = abs(
    [0],
    app(v('sortBy', 'Data.Array'), [abs([1, 2], ordImpl('ordIntImpl', loc(2), loc(1))), loc(0)]),
  );
  const sortNums = abs([0], app(v('sort', 'Data.Array'), [v('ordNumber', 'Data.Ord'), loc(0)]));

  const php = render([
    nonRec('sortInts', sortInts),
    nonRec('sortStrs', sortStrs),
    nonRec('sortDescInts', sortDescInts),
    nonRec('sortNums', sortNums),
  ]);
  assert.match(php, /\\sort\(\$__as_out_\d+, \\SORT_REGULAR\)/, 'expected regular int sort');
  assert.match(php, /\\sort\(\$__as_out_\d+, \\SORT_STRING\)/, 'expected string sort');
  assert.match(
    php,
    /\\rsort\(\$__as_out_\d+, \\SORT_REGULAR\)/,
    'expected reversed regular int rsort',
  );
  const sortNumsSlice = php.slice(php.indexOf('majDemo_sortmajNums'));
  assert.doesNotMatch(sortNumsSlice, /\\sort\(/, 'expected ordNumber refused from native \\sort');

  runPhpWithStubs(
    php,
    `
    $orig = [4, 1, 3, 2];
    $s1 = \\Demo\\majDemo_sortmajInts__phpurs_exact($orig);
    $s2 = \\Demo\\majDemo_sortmajDescmajInts__phpurs_exact($orig);
    $s3 = \\Demo\\majDemo_sortmajStrs__phpurs_exact(['b', 'a', 'c']);
    if ($orig !== [4, 1, 3, 2]) { throw new \\Exception('mutated input!'); }
    if ([$s1, $s2, $s3] !== [[1, 2, 3, 4], [4, 3, 2, 1], ['a', 'b', 'c']]) {
      throw new \\Exception('mismatch: ' . json_encode([$s1, $s2, $s3]));
    }
    `,
  );
});

test('ArrayLoops.Sort: uses \\SORT_REGULAR for Int and lowers sortBy key projections (asc and desc)', () => {
  const sortByAsc = abs(
    [0],
    app(v('sortBy', 'Data.Array'), [
      abs([1, 2], ordImpl('ordIntImpl', prop(loc(1), 'k'), prop(loc(2), 'k'))),
      loc(0),
    ]),
  );
  const sortByDesc = abs(
    [0],
    app(v('sortBy', 'Data.Array'), [
      abs([1, 2], ordImpl('ordIntImpl', prop(loc(2), 'k'), prop(loc(1), 'k'))),
      loc(0),
    ]),
  );
  const sortStr = abs([0], app(v('sort', 'Data.Array'), [v('ordString', 'Data.Ord'), loc(0)]));

  const php = render([
    nonRec('sortAscKey', sortByAsc),
    nonRec('sortDescKey', sortByDesc),
    nonRec('sortStr', sortStr),
  ]);

  assert.match(
    php,
    /\\array_multisort\([^;]+\\SORT_REGULAR/,
    'expected ascending array_multisort SORT_REGULAR',
  );
  assert.match(
    php,
    /\\array_multisort\([^;]+\\SORT_DESC, \\SORT_REGULAR/,
    'expected descending array_multisort',
  );
  assert.match(
    php,
    /\\sort\(\$__as_out_\d+, \\SORT_STRING\)/,
    'expected string sort to keep SORT_STRING',
  );
  assert.doesNotMatch(php, /Data_Array_sortBy/, 'expected sortBy key projections lowered inline');

  runPhpWithStubs(
    php,
    `
$orig = [
  (object)["k" => 2, "id" => "a"],
  (object)["k" => 5, "id" => "b"],
  (object)["k" => 2, "id" => "c"],
  (object)["k" => 1, "id" => "d"],
];
$asc = \\Demo\\majDemo_sortmajAscmajKey__phpurs_exact($orig);
$desc = \\Demo\\majDemo_sortmajDescmajKey__phpurs_exact($orig);
$strs = \\Demo\\majDemo_sortmajStr__phpurs_exact(["1", "01", "2", "10"]);
if (array_map(fn($o) => $o->id, $asc) !== ['d', 'a', 'c', 'b']) throw new Exception("asc fail");
if (array_map(fn($o) => $o->id, $desc) !== ['b', 'a', 'c', 'd']) throw new Exception("desc fail");
if (array_map(fn($o) => $o->id, $orig) !== ['a', 'b', 'c', 'd']) throw new Exception("cow fail");
if ($strs !== ['01', '1', '10', '2']) throw new Exception("str fail");
`,
  );
});

test('ArrayLoops.Sort: lowers PBO-inlined sortByImpl across Int/String keys while refusing Number', () => {
  const ordToInt = () =>
    abs(
      [9],
      branch(
        [
          [isTag('GT', 'Data.Ordering', loc(9)), lit(1)],
          [isTag('EQ', 'Data.Ordering', loc(9)), lit(0)],
          [isTag('LT', 'Data.Ordering', loc(9)), lit(-1)],
        ],
        fail('ordering'),
      ),
    );
  const sortImplIntKey = abs(
    [0],
    uapp(v('sortByImpl', 'Data.Array'), [
      abs([1, 2], ordImpl('ordIntImpl', prop(loc(1), 'w'), prop(loc(2), 'w'))),
      ordToInt(),
      loc(0),
    ]),
  );
  const sortImplStrKey = abs(
    [0],
    uapp(v('sortByImpl', 'Data.Array'), [
      abs([1, 2], ordImpl('ordStringImpl', prop(loc(1), 's'), prop(loc(2), 's'))),
      ordToInt(),
      loc(0),
    ]),
  );
  const sortImplNumKey = abs(
    [0],
    uapp(v('sortByImpl', 'Data.Array'), [
      abs([1, 2], ordImpl('ordNumberImpl', prop(loc(1), 'x'), prop(loc(2), 'x'))),
      ordToInt(),
      loc(0),
    ]),
  );

  const php = render([
    nonRec('sortImplIntKey', sortImplIntKey),
    nonRec('sortImplStrKey', sortImplStrKey),
    nonRec('sortImplNumKey', sortImplNumKey),
  ]);

  const intSec = php.slice(
    php.indexOf('// Demo_sortImplIntKey'),
    php.indexOf('// Demo_sortImplStrKey'),
  );
  const strSec = php.slice(
    php.indexOf('// Demo_sortImplStrKey'),
    php.indexOf('// Demo_sortImplNumKey'),
  );
  const numSec = php.slice(php.indexOf('// Demo_sortImplNumKey'));
  assert.match(intSec, /\\array_multisort\([^;]+\\SORT_REGULAR/, 'int key sortByImpl lowered');
  assert.match(strSec, /\\array_multisort\([^;]+\\SORT_STRING/, 'string key sortByImpl lowered');
  assert.doesNotMatch(numSec, /\\array_multisort/, 'number key sortByImpl must not lower');

  runPhpWithStubs(
    php,
    `
$ints = [(object)['w'=>3,'id'=>'a'], (object)['w'=>1,'id'=>'b'], (object)['w'=>3,'id'=>'c']];
$sInt = \\Demo\\majDemo_sortmajImplmajIntmajKey__phpurs_exact($ints);
if (array_map(fn($o) => $o->id, $sInt) !== ['b', 'a', 'c']) throw new \\Exception('sortByImpl int stability');
if (array_map(fn($o) => $o->id, $ints) !== ['a', 'b', 'c']) throw new \\Exception('sortByImpl int cow');
$strs = [(object)['s'=>'2','id'=>'a'], (object)['s'=>'10','id'=>'b'], (object)['s'=>'01','id'=>'c'], (object)['s'=>'1','id'=>'d']];
$sStr = \\Demo\\majDemo_sortmajImplmajStrmajKey__phpurs_exact($strs);
if (array_map(fn($o) => $o->id, $sStr) !== ['c', 'd', 'b', 'a']) throw new \\Exception('sortByImpl str numeric parity');
`,
  );
});
