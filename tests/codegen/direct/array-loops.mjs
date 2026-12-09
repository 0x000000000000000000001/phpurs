// Regression tests for ArrayLoops codegen lowering: fused map/filter/fold,
// composeImpl indexed folds, enumFromTo, List pipelines, sortWith, nub,
// foldM (Either/Effect), and sparse-array / iterator fallback parity.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Tuple,
  v,
  loc,
  lit,
  app,
  abs,
  prop,
  ctor,
  productField,
  add,
  mulInt,
  lt,
  gtInt,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('ArrayLoops: array fusion, composeImpl, enumFromTo, List loops, sortWith, nub, foldM & sparse parity', () => {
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
  // Point-free foldlArray <<< mapWithIndexArray Tuple (scalarized Tuple).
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
          new S.Branch(
            [
              new S.Pair(
                gtInt(loc(1), lit(0)),
                ctor('Just', 'Data.Maybe', [mulInt(loc(1), lit(10))]),
              ),
            ],
            ctor('Nothing', 'Data.Maybe', []),
          ),
        ),
        loc(0),
      ]),
    ),
  );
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
  const sortRec = new Tuple(
    'sortRec',
    abs(
      [0],
      app(v('sortWith', 'Data.Array'), [
        v('ordInt', 'Data.Ord'),
        abs([1], prop(loc(1), 'k')),
        loc(0),
      ]),
    ),
  );
  const nubStr = new Tuple(
    'nubStr',
    abs([0], app(v('nub', 'Data.Array'), [v('ordString', 'Data.Ord'), loc(0)])),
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
          new S.Branch(
            [new S.Pair(lt(loc(2), lit(0)), ctor('Left', 'Data.Either', [loc(2)]))],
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
      new S.EffectDefer(
        app(v('foldM', 'Data.Foldable'), [
          v('foldableArray', 'Data.Foldable'),
          v('monadEffect', 'Effect'),
          abs([1, 2], new S.EffectDefer(new S.EffectPure(add(loc(1), loc(2))))),
          lit(0),
          loc(0),
        ]),
      ),
    ),
  );

  const php = render([
    {
      recursive: false,
      bindings: [
        fusedMapMap,
        indexedSum,
        filterEven,
        mapMaybePos,
        enumArr,
        listPipe,
        sortRec,
        nubStr,
        foldMEither,
        foldMEffect,
      ],
    },
  ]);
  const idxSec = php.slice(php.indexOf('// Demo_indexedSum'), php.indexOf('// Demo_filterEven'));
  assert.doesNotMatch(
    idxSec,
    /new \\Data\\Tuple\\Data_Tuple_Tuple/,
    'Tuple scalarized in fused indexed fold',
  );
  assert.match(php, /\\array_multisort/, 'sortWith ordInt lowers to stable array_multisort');
  assert.match(php, /\\range\(/, 'enumFromTo Int->Array lowers to range');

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
if (\\Demo\\majDemo_enummajArr(1, 4) !== [1, 2, 3, 4]) throw new \\Exception('enumArr asc');
if (\\Demo\\majDemo_enummajArr(4, 4) !== [4]) throw new \\Exception('enumArr eq');
if (\\Demo\\majDemo_enummajArr(4, 2) !== [4, 3, 2]) throw new \\Exception('enumArr desc');
if (\\Demo\\majDemo_listmajPipe(1, 5) !== 24) throw new \\Exception('listPipe asc');
if (\\Demo\\majDemo_listmajPipe(5, 1) !== 24) throw new \\Exception('listPipe desc');
$recs = [(object)['k'=>2,'id'=>'a'], (object)['k'=>1,'id'=>'b'], (object)['k'=>2,'id'=>'c']];
$sorted = \\Demo\\majDemo_sortmajRec($recs);
if ([$sorted[0]->id, $sorted[1]->id, $sorted[2]->id] !== ['b', 'a', 'c']) throw new \\Exception('sortWith stability');
if (\\Demo\\majDemo_nubmajStr(['01', '1', '01', 'a', '1', 'b']) !== ['01', '1', 'a', 'b']) throw new \\Exception('nub numeric string keys');
$fm1 = \\Demo\\majDemo_foldmajMmajEither([1, 2, 3]);
$fm2 = \\Demo\\majDemo_foldmajMmajEither([1, -7, 3]);
if (!($fm1 instanceof \\Data\\Either\\Data_Either_Right) || $fm1->value0 !== 6) throw new \\Exception('foldM Right');
if (!($fm2 instanceof \\Data\\Either\\Data_Either_Left) || $fm2->value0 !== -7) throw new \\Exception('foldM Left');
if ((\\Demo\\majDemo_foldmajMmajEffect([10, 20, 30]))() !== 60) throw new \\Exception('foldM Effect');
`,
  );
});
