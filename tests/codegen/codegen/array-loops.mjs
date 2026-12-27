// Regression tests for ArrayLoops codegen lowering: fused map/filter/fold,
// composeImpl indexed folds, enumFromTo, List pipelines, foldM (Either/Effect),
// Eq, \array_sum Fold, FoldScalar (record/COW snoc/LetRec), and arrayBind.
// (Sort/nub live in array-sort-nub.mjs; unfold/traverse live in array-unfold-traverse.mjs.)
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  Tuple,
  v,
  loc,
  lit,
  litNum,
  litStr,
  litArr,
  app,
  uapp,
  abs,
  let_,
  letRec,
  branch,
  defer,
  epure,
  nonRec,
  rec,
  prop,
  ctor,
  productField,
  add,
  addNum,
  mulInt,
  lt,
  gtInt,
  eqInt,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('ArrayLoops: fused map/filter, mapMaybe, indexed composeImpl fold, and sparse/iterator parity', () => {
  const fusedMapMap = new Tuple(
    'fusedMapMap',
    abs(
      [0],
      app(v('arrayMap', 'Data.Functor'), [
        abs([1], mulInt(loc(1), lit(3))),
        app(v('arrayMap', 'Data.Functor'), [abs([2], add(loc(2), lit(1))), loc(0)]),
      ]),
    ),
  );
  const indexedSum = new Tuple(
    'indexedSum',
    app(v('composeImpl', 'Control.Semigroupoid'), [
      app(v('foldlArray', 'Data.Foldable'), [
        abs(
          [0, 1],
          add(
            loc(0),
            mulInt(
              add(productField(loc(1), 'Tuple', 0, 'Data.Tuple'), lit(1)),
              productField(loc(1), 'Tuple', 1, 'Data.Tuple'),
            ),
          ),
        ),
        lit(0),
      ]),
      app(v('mapWithIndexArray', 'Data.FunctorWithIndex'), [v('Tuple', 'Data.Tuple')]),
    ]),
  );
  const filterEven = new Tuple(
    'filterEven',
    abs([0], app(v('filterImpl', 'Data.Array'), [abs([1], gtInt(loc(1), lit(2))), loc(0)])),
  );
  const mapMaybePos = new Tuple(
    'mapMaybePos',
    abs(
      [0],
      app(v('mapMaybe', 'Data.Array'), [
        abs(
          [1],
          branch(
            [[gtInt(loc(1), lit(0)), ctor('Just', 'Data.Maybe', [mulInt(loc(1), lit(10))])]],
            ctor('Nothing', 'Data.Maybe', []),
          ),
        ),
        loc(0),
      ]),
    ),
  );

  const php = render([
    { recursive: false, bindings: [fusedMapMap, indexedSum, filterEven, mapMaybePos] },
  ]);
  const idxSec = php.slice(php.indexOf('// Demo_indexedSum'), php.indexOf('// Demo_filterEven'));
  assert.doesNotMatch(
    idxSec,
    /new \\Data\\Tuple\\Data_Tuple_Tuple/,
    'Tuple scalarized in fused indexed fold',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_fusedmajMapmajMap([1, 2, 3]) !== [6, 9, 12]) throw new \\Exception('fusedMapMap');
$sparse = [9 => 1, 'k' => 2, 0 => 3];
if (\\Demo\\majDemo_fusedmajMapmajMap($sparse) !== [6, 9, 12]) throw new \\Exception('fusedMapMap sparse');
if (\\Demo\\majDemo_filtermajEven($sparse) !== [3]) throw new \\Exception('filterEven sparse');
if (\\Demo\\majDemo_filtermajEven(new \\ArrayIterator([1, 4, 2, 5])) !== [4, 5]) throw new \\Exception('filterEven iter');
$idxFn = $GLOBALS['Demo_indexedSum'];
if ($idxFn([10, 20, 30]) !== 140) throw new \\Exception('indexedSum');
if (\\Demo\\majDemo_mapmajMaybemajPos([-1, 0, 2, 5]) !== [20, 50]) throw new \\Exception('mapMaybePos');
`,
  );
});

test('ArrayLoops: enumFromTo, List pipelines, and foldM (Either and Effect)', () => {
  const enumArr = new Tuple(
    'enumArr',
    abs(
      [0, 1],
      app(v('enumFromTo', 'Data.Enum'), [
        v('enumInt', 'Data.Enum'),
        v('unfoldable1Array', 'Data.Unfoldable1'),
        loc(0),
        loc(1),
      ]),
    ),
  );
  const listPipe = new Tuple(
    'listPipe',
    abs(
      [0, 1],
      app(prop(v('foldableList', 'Data.List.Types'), 'foldl'), [
        abs([2, 3], add(loc(2), loc(3))),
        lit(0),
        app(v('listMap', 'Data.List.Types'), [
          abs([4], mulInt(loc(4), lit(2))),
          app(v('filter', 'Data.List'), [
            abs([5], gtInt(loc(5), lit(2))),
            app(v('enumFromTo', 'Data.Enum'), [
              v('enumInt', 'Data.Enum'),
              v('unfoldable1List', 'Data.List.Types'),
              loc(0),
              loc(1),
            ]),
          ]),
        ]),
      ]),
    ),
  );
  const foldMEither = new Tuple(
    'foldMEither',
    abs(
      [0],
      app(v('foldM', 'Data.Foldable'), [
        v('foldableArray', 'Data.Foldable'),
        v('monadEither', 'Data.Either'),
        abs(
          [1, 2],
          branch(
            [[lt(loc(2), lit(0)), ctor('Left', 'Data.Either', [loc(2)])]],
            ctor('Right', 'Data.Either', [add(loc(1), loc(2))]),
          ),
        ),
        lit(0),
        loc(0),
      ]),
    ),
  );
  const foldMEffect = new Tuple(
    'foldMEffect',
    abs(
      [0],
      defer(
        app(v('foldM', 'Data.Foldable'), [
          v('foldableArray', 'Data.Foldable'),
          v('monadEffect', 'Effect'),
          abs([1, 2], defer(epure(add(loc(1), loc(2))))),
          lit(0),
          loc(0),
        ]),
      ),
    ),
  );

  const php = render([
    { recursive: false, bindings: [enumArr, listPipe, foldMEither, foldMEffect] },
  ]);
  assert.match(php, /\\range\(/, 'enumFromTo Int->Array lowers to range');

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_enummajArr(1, 4) !== [1, 2, 3, 4]) throw new \\Exception('enumArr asc');
if (\\Demo\\majDemo_enummajArr(4, 4) !== [4]) throw new \\Exception('enumArr eq');
if (\\Demo\\majDemo_enummajArr(4, 2) !== [4, 3, 2]) throw new \\Exception('enumArr desc');
if (\\Demo\\majDemo_listmajPipe(1, 5) !== 24) throw new \\Exception('listPipe asc');
if (\\Demo\\majDemo_listmajPipe(5, 1) !== 24) throw new \\Exception('listPipe desc');
$fm1 = \\Demo\\majDemo_foldmajMmajEither([1, 2, 3]);
$fm2 = \\Demo\\majDemo_foldmajMmajEither([1, -7, 3]);
if (!($fm1 instanceof \\Data\\Either\\Data_Either_Right) || $fm1->value0 !== 6) throw new \\Exception('foldM Right');
if (!($fm2 instanceof \\Data\\Either\\Data_Either_Left) || $fm2->value0 !== -7) throw new \\Exception('foldM Left');
if ((\\Demo\\majDemo_foldmajMmajEffect([10, 20, 30]))() !== 60) throw new \\Exception('foldM Effect');
`,
  );
});

test('ArrayLoops.Eq: lowers eqArray and eqArrayImpl inline with custom Eq fallback', () => {
  const eqInts = abs(
    [0, 1],
    app(prop(app(v('eqArray', 'Data.Eq'), [v('eqInt', 'Data.Eq')]), 'eq'), [loc(0), loc(1)]),
  );
  const eqCustom = abs(
    [0, 1, 2],
    app(prop(app(v('eqArray', 'Data.Eq'), [loc(0)]), 'eq'), [loc(1), loc(2)]),
  );
  const eqImplFn = abs(
    [0, 1],
    app(v('eqArrayImpl', 'Data.Eq'), [abs([2, 3], eqInt(loc(2), loc(3))), loc(0), loc(1)]),
  );

  const php = render([
    nonRec('eqInts', eqInts),
    nonRec('eqCustom', eqCustom),
    nonRec('eqImplFn', eqImplFn),
  ]);
  assert.doesNotMatch(php, /Data_Eq_eqArray/, 'expected eqArray & eqArrayImpl lowered inline');

  runPhpWithStubs(
    php,
    `
    $dict = (object)['eq' => fn($a, $b) => strtolower($a) === strtolower($b)];
    $got = [
      \\Demo\\majDemo_eqmajInts__phpurs_exact([1, 2, 3], [1, 2, 3]),
      \\Demo\\majDemo_eqmajInts__phpurs_exact([1, 2, 3], [1, 2, 4]),
      \\Demo\\majDemo_eqmajInts__phpurs_exact([1, 2], [1, 2, 3]),
      \\Demo\\majDemo_eqmajCustom__phpurs_exact($dict, ['Ab', 'Cd'], ['ab', 'CD']),
      \\Demo\\majDemo_eqmajCustom__phpurs_exact($dict, ['Ab', 'Cd'], ['ab', 'XX']),
      \\Demo\\majDemo_eqmajCustom__phpurs_exact($dict, ['Ab'], ['ab', 'CD']),
      \\Demo\\majDemo_eqmajImplmajFn__phpurs_exact([4, 5], [4, 5]),
      \\Demo\\majDemo_eqmajImplmajFn__phpurs_exact([4, 5], [4, 6]),
    ];
    if ($got !== [true, false, false, true, false, false, true, false]) {
      throw new \\Exception('mismatch: ' . json_encode($got));
    }
    `,
  );
});

test('ArrayLoops.Fold: lowers Int and Number sum folds to \\array_sum', () => {
  const sumWithInit = abs(
    [0, 1],
    app(v('foldlArray', 'Data.Foldable'), [abs([2, 3], add(loc(2), loc(3))), loc(0), loc(1)]),
  );
  const sumFloats = abs(
    [0],
    app(v('foldlArray', 'Data.Foldable'), [
      abs([1, 2], addNum(loc(1), loc(2))),
      litNum(0.0),
      loc(0),
    ]),
  );
  const sumFoldr = abs(
    [0],
    app(v('foldrArray', 'Data.Foldable'), [abs([1, 2], add(loc(1), loc(2))), lit(5), loc(0)]),
  );

  const php = render([
    nonRec('sumWithInit', sumWithInit),
    nonRec('sumFloats', sumFloats),
    nonRec('sumFoldr', sumFoldr),
  ]);
  assert.match(php, /\\array_sum\(/, 'expected Int/Number sum lowered to \\array_sum');

  runPhpWithStubs(
    php,
    `
    $got = [
      \\Demo\\majDemo_summajWithmajInit__phpurs_exact(7, [1, 2, 3]),
      \\Demo\\majDemo_summajFloats__phpurs_exact([1.5, 2.25]),
      \\is_float(\\Demo\\majDemo_summajFloats__phpurs_exact([])),
      \\Demo\\majDemo_summajFoldr__phpurs_exact([2, 3, 4]),
    ];
    if ($got !== [13, 3.75, true, 14]) {
      throw new \\Exception('mismatch: ' . json_encode($got));
    }
    `,
  );
});

test('ArrayLoops.FoldScalar & arrayBind: record scalarization, COW snoc, and inline arrayBind', () => {
  const foldRec = abs(
    [0],
    app(v('foldlArray', 'Data.Foldable'), [
      abs(
        [1, 2],
        branch(
          [[eqInt(loc(2), lit(0)), loc(1)]],
          rec([
            ['a', prop(loc(1), 'b')],
            ['b', add(prop(loc(1), 'a'), loc(2))],
            ['ys', app(v('snoc', 'Data.Array'), [prop(loc(1), 'ys'), loc(2)])],
          ]),
        ),
      ),
      rec([
        ['a', lit(1)],
        ['b', lit(2)],
        ['ys', litArr([])],
      ]),
      loc(0),
    ]),
  );

  const foldSnoc = abs(
    [0, 1],
    app(v('foldlArray', 'Data.Foldable'), [
      abs(
        [2, 3],
        branch([[gtInt(loc(3), lit(0)), app(v('snoc', 'Data.Array'), [loc(2), loc(3)])]], loc(2)),
      ),
      loc(0),
      loc(1),
    ]),
  );

  const flatBind = abs(
    [0],
    app(v('arrayBind', 'Control.Bind'), [loc(0), abs([1], litArr([loc(1), add(loc(1), lit(10))]))]),
  );

  const php = render([
    nonRec('foldRec', foldRec),
    nonRec('foldSnoc', foldSnoc),
    nonRec('flatBind', flatBind),
  ]);

  const foldRecSlice = php.slice(
    php.indexOf('// Demo_foldRec'),
    php.indexOf('function majDemo_foldmajRec('),
  );
  const whileBody = foldRecSlice.slice(
    foldRecSlice.indexOf('while'),
    foldRecSlice.indexOf('return (object)'),
  );
  assert.doesNotMatch(
    whileBody,
    /\(object\)\[/,
    'expected zero record allocations inside scalarized foldl loop',
  );
  assert.doesNotMatch(
    whileBody,
    /Data_Array_snoc/,
    'expected in-place COW push inside scalarized foldl',
  );

  const foldSnocSlice = php.slice(php.indexOf('// Demo_foldSnoc'), php.indexOf('// Demo_flatBind'));
  assert.doesNotMatch(foldSnocSlice, /Data_Array_snoc/, 'expected direct [] push in snoc foldl');

  const bindSlice = php.slice(php.indexOf('// Demo_flatBind'));
  assert.doesNotMatch(bindSlice, /arraymajBind/, 'expected Control.Bind.arrayBind lowered inline');

  runPhpWithStubs(
    php,
    `
$r = \\Demo\\majDemo_foldmajRec__phpurs_exact([3, 0, 5]);
$shared = [99];
$s = \\Demo\\majDemo_foldmajSnoc__phpurs_exact($shared, [-1, 4, 0, 7]);
$b = \\Demo\\majDemo_flatmajBind__phpurs_exact([1, 2, 3]);
if ($r->a !== 4 || $r->b !== 7 || $r->ys !== [3, 5]) throw new Exception("rec fail");
if ($shared !== [99]) throw new Exception("cow fail");
if ($s !== [99, 4, 7]) throw new Exception("snoc fail");
if ($b !== [1, 11, 2, 12, 3, 13]) throw new Exception("bind fail");
`,
  );
});

test('ArrayLoops.FoldScalar: scalarizes record across non-capturing LetRec', () => {
  const foldExpr = abs(
    [1],
    app(v('foldlArray', 'Data.Foldable'), [
      abs(
        [2, 3],
        branch(
          [
            [
              letRec(
                4,
                [['chk', abs([5], gtInt(loc(5), lit(100)))]],
                app(loc(4), [prop(loc(2), 'sum')]),
              ),
              loc(2),
            ],
          ],
          rec([
            ['sum', add(prop(loc(2), 'sum'), loc(3))],
            ['out', app(v('snoc', 'Data.Array'), [prop(loc(2), 'out'), loc(3)])],
          ]),
        ),
      ),
      rec([
        ['sum', lit(0)],
        ['out', litArr([])],
      ]),
      loc(1),
    ]),
  );
  const foldPhp = render([nonRec('run', foldExpr)]);
  assert.match(foldPhp, /__al_fs_/, 'FoldScalar scalarizes record across non-capturing LetRec');
  assert.doesNotMatch(foldPhp, /snoc/, 'FoldScalar lowers snoc field update to COW push');
});

test('ArrayLoops.Map: deforests LitArray-leaf arrayBind across Int/String/Record branches', () => {
  const bindBranch = abs(
    [0],
    app(v('arrayBind', 'Control.Bind'), [
      loc(0),
      abs(
        [1],
        let_(
          2,
          add(prop(loc(1), 'n'), lit(1)),
          branch(
            [
              [
                gtInt(loc(2), lit(0)),
                litArr([
                  rec([
                    ['v', loc(2)],
                    ['tag', prop(loc(1), 'tag')],
                  ]),
                ]),
              ],
              [
                eqInt(loc(2), lit(0)),
                litArr([
                  rec([
                    ['v', lit(0)],
                    ['tag', litStr('z1')],
                  ]),
                  rec([
                    ['v', lit(0)],
                    ['tag', litStr('z2')],
                  ]),
                ]),
              ],
            ],
            litArr([]),
          ),
        ),
      ),
    ]),
  );
  const php = render([nonRec('bindBranch', bindBranch)]);
  assert.doesNotMatch(
    php,
    /__al_sub_/,
    'expected LitArray leaves pushed directly without temp sub-array',
  );
  assert.doesNotMatch(php, /arraymajBind/, 'expected arrayBind lowered inline');

  runPhpWithStubs(
    php,
    `
$in = [
  (object)['n' => -3, 'tag' => 'drop'],
  (object)['n' => -1, 'tag' => 'zero'],
  (object)['n' => 4, 'tag' => 'keep'],
];
$out = \\Demo\\majDemo_bindmajBranch__phpurs_exact($in);
if (count($out) !== 3 || $out[0]->tag !== 'z1' || $out[1]->tag !== 'z2' || $out[2]->v !== 5 || $out[2]->tag !== 'keep') {
  throw new \\Exception('bindBranch mismatch: ' . json_encode($out));
}
$iterOut = \\Demo\\majDemo_bindmajBranch__phpurs_exact(new \\ArrayIterator($in));
if (count($iterOut) !== 3 || $iterOut[2]->v !== 5) {
  throw new \\Exception('bindBranch iterator mismatch');
}
`,
  );
});

test('ArrayLoops: map id elision, map toCharCode(toCharArray), mapVar intrinsics, and fromFoldable List fusion', () => {
  const mapId = abs([0], app(v('arrayMap', 'Data.Functor'), [abs([1], loc(1)), loc(0)]));
  const mapToCodes = abs(
    [0],
    app(v('arrayMap', 'Data.Functor'), [
      v('toCharCode', 'Data.Enum'),
      app(v('toCharArray', 'Data.String.CodeUnits'), [loc(0)]),
    ]),
  );
  const mapShowInt = abs(
    [0],
    app(v('arrayMap', 'Data.Functor'), [v('showIntImpl', 'Data.Show'), loc(0)]),
  );
  const listToArr = abs(
    [0],
    uapp(v('fromFoldableImpl', 'Data.Array'), [
      prop(v('foldableList', 'Data.List.Types'), 'foldr'),
      loc(0),
    ]),
  );
  const revListToArr = abs(
    [0],
    uapp(v('fromFoldableImpl', 'Data.Array'), [
      prop(v('foldableList', 'Data.List.Types'), 'foldr'),
      app(v('reverse', 'Data.List'), [loc(0)]),
    ]),
  );

  const php = render([
    nonRec('mapId', mapId),
    nonRec('mapToCodes', mapToCodes),
    nonRec('mapShowInt', mapShowInt),
    nonRec('listToArr', listToArr),
    nonRec('revListToArr', revListToArr),
  ]);

  const idSec = php.slice(
    php.indexOf('function majDemo_mapmajId__phpurs_exact('),
    php.indexOf('function majDemo_mapmajId('),
  );
  assert.doesNotMatch(idSec, /while\s*\(/, 'map id elides array copy loop');
  assert.match(php, /\\unpack\("C\*",/, 'map toCharCode(toCharArray) fuses ASCII unpack fast path');
  assert.doesNotMatch(php, /Data_Show_showIntImpl/, 'map showIntImpl inlines (string) cast');
  assert.doesNotMatch(
    php,
    /Data_Array_fromFoldableImpl/,
    'fromFoldableImpl on List lowered directly',
  );
  assert.match(php, /\\array_reverse\(/, 'fromFoldable (List.reverse xs) fuses into array_reverse');

  const stubs = `
namespace Data\\String\\CodeUnits {
  function majData_majString_majCodemajUnits_tomajCharmajArray__phpurs_exact($s) {
    return \\mb_str_split($s, 1, 'UTF-8');
  }
}
`;
  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_mapmajId__phpurs_exact([1, 'a', true]) !== [1, 'a', true]) throw new \\Exception('mapId');
if (\\Demo\\majDemo_mapmajTomajCodes__phpurs_exact('') !== []) throw new \\Exception('codes empty');
if (\\Demo\\majDemo_mapmajTomajCodes__phpurs_exact("A\\x00z") !== [65, 0, 122]) throw new \\Exception('codes ascii+nul');
if (\\Demo\\majDemo_mapmajTomajCodes__phpurs_exact("é") !== [233]) throw new \\Exception('codes utf8');
if (\\Demo\\majDemo_mapmajShowmajInt__phpurs_exact([-1, 0, 42]) !== ['-1', '0', '42']) throw new \\Exception('mapShowInt');

$nil = \\Data\\List\\Types\\Data_List_Types_Nil::$instance;
$c = fn($h, $t) => new \\Data\\List\\Types\\Data_List_Types_Cons($h, $t);
$lst = $c(1, $c('two', $c(-0.0, $c((object)['k' => true], $nil))));
$arr = \\Demo\\majDemo_listmajTomajArr__phpurs_exact($lst);
$rev = \\Demo\\majDemo_revmajListmajTomajArr__phpurs_exact($lst);
if (\\Demo\\majDemo_listmajTomajArr__phpurs_exact($nil) !== []) throw new \\Exception('list empty');
if (\\Demo\\majDemo_revmajListmajTomajArr__phpurs_exact($nil) !== []) throw new \\Exception('rev empty');
if ($arr[0] !== 1 || $arr[1] !== 'two' || !($arr[2] === 0.0 && \\atan2($arr[2], -1.0) < 0.0) || $arr[3]->k !== true) {
  throw new \\Exception('listToArr mismatch');
}
if ($rev[3] !== 1 || $rev[2] !== 'two' || !($rev[1] === 0.0 && \\atan2($rev[1], -1.0) < 0.0) || $rev[0]->k !== true) {
  throw new \\Exception('revListToArr mismatch');
}
`,
    stubs,
  );
});
