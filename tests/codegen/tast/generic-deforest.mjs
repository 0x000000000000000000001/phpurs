// Regression tests for the GenericDeforest TAST pass: eliminating
// Data.Generic.Rep wrappers for genericEq, genericCompare, and genericShow.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Tuple,
  int,
  str,
  v,
  loc,
  litStr,
  app,
  abs,
  rec,
  ctor,
  sumField,
  isTag,
  render,
  orderingStub,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('GenericDeforest: eliminates Generic.Rep for genericEq, genericCompare, and genericShow', () => {
  const genCtor = (name, args) => ctor(name, 'Data.Generic.Rep', args, name);
  const fldItem = (e, ctorName, i) => sumField(e, ctorName, 'Item', i, 'Demo');

  // genericItem.from maps Empty | One Int | Pair Int String into Data.Generic.Rep sum-of-products.
  const genericItem = new Tuple(
    'genericItem',
    rec([
      [
        'from',
        abs(
          [0],
          new S.Branch(
            [
              new S.Pair(
                isTag('Empty', 'Demo', loc(0)),
                genCtor('Inl', [genCtor('NoArguments', [])]),
              ),
              new S.Pair(
                isTag('One', 'Demo', loc(0)),
                genCtor('Inr', [genCtor('Inl', [fldItem(loc(0), 'One', 0)])]),
              ),
              new S.Pair(
                isTag('Pair', 'Demo', loc(0)),
                genCtor('Inr', [
                  genCtor('Inr', [
                    genCtor('Product', [fldItem(loc(0), 'Pair', 0), fldItem(loc(0), 'Pair', 1)]),
                  ]),
                ]),
              ),
            ],
            new S.Fail('unreachable'),
          ),
        ),
      ],
      ['to', abs([0], loc(0))],
    ]),
  );

  // genericEq / genericCompare / genericShow dictionaries matching CoreFn shape.
  const eqRep = app(v('genericEqSum', 'Data.Eq.Generic'), [
    app(v('genericEqConstructor', 'Data.Eq.Generic'), [
      v('genericEqNoArguments', 'Data.Eq.Generic'),
    ]),
    app(v('genericEqSum', 'Data.Eq.Generic'), [
      app(v('genericEqConstructor', 'Data.Eq.Generic'), [
        app(v('genericEqArgument', 'Data.Eq.Generic'), [v('eqInt', 'Data.Eq')]),
      ]),
      app(v('genericEqConstructor', 'Data.Eq.Generic'), [
        app(v('genericEqProduct', 'Data.Eq.Generic'), [
          app(v('genericEqArgument', 'Data.Eq.Generic'), [v('eqInt', 'Data.Eq')]),
          app(v('genericEqArgument', 'Data.Eq.Generic'), [v('eqString', 'Data.Eq')]),
        ]),
      ]),
    ]),
  ]);
  const ordRep = app(v('genericOrdSum', 'Data.Ord.Generic'), [
    app(v('genericOrdConstructor', 'Data.Ord.Generic'), [
      v('genericOrdNoArguments', 'Data.Ord.Generic'),
    ]),
    app(v('genericOrdSum', 'Data.Ord.Generic'), [
      app(v('genericOrdConstructor', 'Data.Ord.Generic'), [
        app(v('genericOrdArgument', 'Data.Ord.Generic'), [v('ordInt', 'Data.Ord')]),
      ]),
      app(v('genericOrdConstructor', 'Data.Ord.Generic'), [
        app(v('genericOrdProduct', 'Data.Ord.Generic'), [
          app(v('genericOrdArgument', 'Data.Ord.Generic'), [v('ordInt', 'Data.Ord')]),
          app(v('genericOrdArgument', 'Data.Ord.Generic'), [v('ordString', 'Data.Ord')]),
        ]),
      ]),
    ]),
  ]);
  const showRep = app(v('genericShowSum', 'Data.Show.Generic'), [
    app(v('genericShowConstructor', 'Data.Show.Generic'), [
      v('genericShowArgsNoArguments', 'Data.Show.Generic'),
      rec([['reflectSymbol', abs([90], litStr('Empty'))]]),
    ]),
    app(v('genericShowSum', 'Data.Show.Generic'), [
      app(v('genericShowConstructor', 'Data.Show.Generic'), [
        app(v('genericShowArgsArgument', 'Data.Show.Generic'), [v('showInt', 'Data.Show')]),
        rec([['reflectSymbol', abs([91], litStr('One'))]]),
      ]),
      app(v('genericShowConstructor', 'Data.Show.Generic'), [
        app(v('genericShowArgsProduct', 'Data.Show.Generic'), [
          app(v('genericShowArgsArgument', 'Data.Show.Generic'), [v('showInt', 'Data.Show')]),
          app(v('genericShowArgsArgument', 'Data.Show.Generic'), [v('showString', 'Data.Show')]),
        ]),
        rec([['reflectSymbol', abs([92], litStr('Pair'))]]),
      ]),
    ]),
  ]);

  const eqItem = new Tuple(
    'eqItem',
    app(v('genericEq', 'Data.Eq.Generic'), [v('genericItem'), eqRep]),
  );
  const cmpItem = new Tuple(
    'cmpItem',
    app(v('genericCompare', 'Data.Ord.Generic'), [v('genericItem'), ordRep]),
  );
  const showItem = new Tuple(
    'showItem',
    app(v('genericShow', 'Data.Show.Generic'), [v('genericItem'), showRep]),
  );

  const php = render([{ recursive: false, bindings: [genericItem, eqItem, cmpItem, showItem] }], {
    dataDecls: [
      {
        name: 'Item',
        vars: [],
        constructors: [
          { name: 'Empty', fields: [] },
          { name: 'One', fields: [int] },
          { name: 'Pair', fields: [int, str] },
        ],
      },
    ],
  });

  const eqSec = php.slice(php.indexOf('// Demo_eqItem'));
  assert.doesNotMatch(
    eqSec,
    /Data_Generic_Rep/,
    'GenericDeforest removes all Generic.Rep wrappers',
  );
  assert.doesNotMatch(
    eqSec,
    /genericEqSum|genericOrdSum|genericShowSum/,
    'Generic dict calls removed',
  );

  const stubs =
    orderingStub +
    `
namespace Data\\Show {
  if (!function_exists(__NAMESPACE__ . '\\\\majData_majShow_showmajStringmajImpl__phpurs_exact')) {
    function majData_majShow_showmajStringmajImpl__phpurs_exact($s) {
      return '"' . str_replace(['\\\\', '"'], ['\\\\\\\\', '\\"'], $s) . '"';
    }
  }
  $GLOBALS['Data_Show_showStringImpl'] ??= static fn($s) => majData_majShow_showmajStringmajImpl__phpurs_exact($s);
}
`;
  runPhpWithStubs(
    php,
    `
$e = \\Demo\\Demo_Empty::$instance;
$o1 = new \\Demo\\Demo_One(42);
$o2 = new \\Demo\\Demo_One(99);
$p1 = new \\Demo\\Demo_Pair(7, '01');
$p2 = new \\Demo\\Demo_Pair(7, '1');
$p3 = new \\Demo\\Demo_Pair(7, 'hi');
if (\\Demo\\majDemo_eqmajItem($e, $e) !== true || \\Demo\\majDemo_eqmajItem($e, $o1) !== false) throw new \\Exception('eq Empty');
if (\\Demo\\majDemo_eqmajItem($o1, $o1) !== true || \\Demo\\majDemo_eqmajItem($o1, $o2) !== false) throw new \\Exception('eq One');
if (\\Demo\\majDemo_eqmajItem($p1, $p2) !== false || \\Demo\\majDemo_eqmajItem($p1, $p1) !== true) throw new \\Exception('eq Pair');
if (\\Demo\\majDemo_cmpmajItem($e, $o1) !== \\Data\\Ordering\\Data_Ordering_LT::$instance) throw new \\Exception('cmp Empty < One');
if (\\Demo\\majDemo_cmpmajItem($o2, $p1) !== \\Data\\Ordering\\Data_Ordering_LT::$instance) throw new \\Exception('cmp One < Pair');
if (\\Demo\\majDemo_cmpmajItem($p1, $p2) !== \\Data\\Ordering\\Data_Ordering_LT::$instance) throw new \\Exception('cmp Pair numeric-string 01 vs 1');
if (\\Demo\\majDemo_cmpmajItem($p2, $p1) !== \\Data\\Ordering\\Data_Ordering_GT::$instance) throw new \\Exception('cmp Pair numeric-string 1 vs 01');
if (\\Demo\\majDemo_cmpmajItem($p1, $p1) !== \\Data\\Ordering\\Data_Ordering_EQ::$instance) throw new \\Exception('cmp Pair EQ');
if (\\Demo\\majDemo_cmpmajItem(new \\Demo\\Demo_Pair(7, 'a'), new \\Demo\\Demo_Pair(7, 'b')) !== \\Data\\Ordering\\Data_Ordering_LT::$instance) throw new \\Exception('cmp Pair a < b');
if (\\Demo\\majDemo_showmajItem($e) !== 'Empty') throw new \\Exception('show Empty: ' . \\Demo\\majDemo_showmajItem($e));
if (\\Demo\\majDemo_showmajItem($o1) !== '(One 42)') throw new \\Exception('show One: ' . \\Demo\\majDemo_showmajItem($o1));
if (\\Demo\\majDemo_showmajItem($p3) !== '(Pair 7 "hi")') throw new \\Exception('show Pair: ' . \\Demo\\majDemo_showmajItem($p3));
`,
    stubs,
  );
});
