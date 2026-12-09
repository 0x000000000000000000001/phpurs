// Regression tests for PureLoops codegen lowering: tailRec and tailRecM
// (Either/Maybe) with parallel record scalarization and escaping-state fallback.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  S,
  Tuple,
  v,
  loc,
  lit,
  litStr,
  app,
  abs,
  rec,
  prop,
  ctor,
  add,
  subInt,
  lt,
  eqInt,
  render,
  runPhpWithStubs,
} from '../fixtures/tast-builders.mjs';

test('PureLoops: tailRec & tailRecM (Either/Maybe) with parallel record scalarization & escape fallback', () => {
  // Fibonacci with cross-field parallel update { n: s.n - 1, a: s.b, b: s.a + s.b }.
  const fibRec = new Tuple(
    'fibRec',
    abs(
      [0],
      app(v('tailRec', 'Control.Monad.Rec.Class'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(
                eqInt(prop(loc(1), 'n'), lit(0)),
                ctor('Done', 'Control.Monad.Rec.Class', [prop(loc(1), 'a')]),
              ),
            ],
            ctor('Loop', 'Control.Monad.Rec.Class', [
              rec([
                ['n', subInt(prop(loc(1), 'n'), lit(1))],
                ['a', prop(loc(1), 'b')],
                ['b', add(prop(loc(1), 'a'), prop(loc(1), 'b'))],
              ]),
            ]),
          ),
        ),
        rec([
          ['n', loc(0)],
          ['a', lit(0)],
          ['b', lit(1)],
        ]),
      ]),
    ),
  );

  // monadRecEither.tailRecM with early Left exit and Right(Done).
  const eitherRec = new Tuple(
    'eitherRec',
    abs(
      [0],
      app(prop(v('monadRecEither', 'Control.Monad.Rec.Class'), 'tailRecM'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(
                lt(prop(loc(1), 'i'), lit(0)),
                ctor('Left', 'Data.Either', [litStr('neg')]),
              ),
              new S.Pair(
                eqInt(prop(loc(1), 'i'), lit(0)),
                ctor('Right', 'Data.Either', [
                  ctor('Done', 'Control.Monad.Rec.Class', [prop(loc(1), 'acc')]),
                ]),
              ),
            ],
            ctor('Right', 'Data.Either', [
              ctor('Loop', 'Control.Monad.Rec.Class', [
                rec([
                  ['i', subInt(prop(loc(1), 'i'), lit(1))],
                  ['acc', add(prop(loc(1), 'acc'), prop(loc(1), 'i'))],
                ]),
              ]),
            ]),
          ),
        ),
        rec([
          ['i', loc(0)],
          ['acc', lit(0)],
        ]),
      ]),
    ),
  );

  // monadRecMaybe.tailRecM with early Nothing exit and Just(Done).
  const maybeRec = new Tuple(
    'maybeRec',
    abs(
      [0],
      app(prop(v('monadRecMaybe', 'Control.Monad.Rec.Class'), 'tailRecM'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(lt(loc(1), lit(0)), ctor('Nothing', 'Data.Maybe', [])),
              new S.Pair(
                eqInt(loc(1), lit(0)),
                ctor('Just', 'Data.Maybe', [ctor('Done', 'Control.Monad.Rec.Class', [lit(42)])]),
              ),
            ],
            ctor('Just', 'Data.Maybe', [
              ctor('Loop', 'Control.Monad.Rec.Class', [subInt(loc(1), lit(1))]),
            ]),
          ),
        ),
        loc(0),
      ]),
    ),
  );

  // Escaping record state (returned directly in Done s) must NOT be scalarized away.
  const escapingRec = new Tuple(
    'escapingRec',
    abs(
      [0],
      app(v('tailRec', 'Control.Monad.Rec.Class'), [
        abs(
          [1],
          new S.Branch(
            [
              new S.Pair(
                eqInt(prop(loc(1), 'k'), lit(0)),
                ctor('Done', 'Control.Monad.Rec.Class', [loc(1)]),
              ),
            ],
            ctor('Loop', 'Control.Monad.Rec.Class', [
              rec([
                ['k', subInt(prop(loc(1), 'k'), lit(1))],
                ['v', add(prop(loc(1), 'v'), lit(2))],
              ]),
            ]),
          ),
        ),
        rec([
          ['k', loc(0)],
          ['v', lit(1)],
        ]),
      ]),
    ),
  );

  const php = render([{ recursive: false, bindings: [fibRec, eitherRec, maybeRec, escapingRec] }]);
  const fibSec = php.slice(php.indexOf('// Demo_fibRec'), php.indexOf('// Demo_eitherRec'));
  assert.doesNotMatch(fibSec, /\(object\)\[/, 'scalarized tailRec allocates zero record objects');
  assert.match(fibSec, /goto tco_pure_loop_/, 'tailRec lowers to flat goto loop');
  assert.doesNotMatch(
    php,
    /Control_Monad_Rec_Class_monadRecEither/,
    'monadRecEither lowered directly',
  );
  assert.doesNotMatch(
    php,
    /Control_Monad_Rec_Class_monadRecMaybe/,
    'monadRecMaybe lowered directly',
  );

  runPhpWithStubs(
    php,
    `
if (\\Demo\\majDemo_fibmajRec(0) !== 0 || \\Demo\\majDemo_fibmajRec(10) !== 55) throw new \\Exception('fibRec');
$eOk = \\Demo\\majDemo_eithermajRec(5);
$eBad = \\Demo\\majDemo_eithermajRec(-1);
if (!($eOk instanceof \\Data\\Either\\Data_Either_Right) || $eOk->value0 !== 15) throw new \\Exception('eitherRec ok');
if (!($eBad instanceof \\Data\\Either\\Data_Either_Left) || $eBad->value0 !== 'neg') throw new \\Exception('eitherRec err');
$mOk = \\Demo\\majDemo_maybemajRec(4);
$mBad = \\Demo\\majDemo_maybemajRec(-2);
if (!($mOk instanceof \\Data\\Maybe\\Data_Maybe_Just) || $mOk->value0 !== 42) throw new \\Exception('maybeRec ok');
if (!($mBad instanceof \\Data\\Maybe\\Data_Maybe_Nothing)) throw new \\Exception('maybeRec err');
$esc = \\Demo\\majDemo_escapingmajRec(3);
if (!is_object($esc) || $esc->k !== 0 || $esc->v !== 7) throw new \\Exception('escapingRec');
`,
  );
});
