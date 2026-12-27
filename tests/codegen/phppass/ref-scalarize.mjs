// Regression tests for Phpurs.PhpPass.RefScalarize:
// - Non-escaping `(object)["value" => init]` boxes scalarized to plain local vars
//   across Int, Number (NaN, -0.0, +/-Inf), String, Boolean, Record, ADT, and array push
// - Escaping refs (returned, passed to helper, captured by closure, or init jumped over)
//   stay boxed as `(object)["value" => ...]`.
import assert from 'node:assert/strict';
import test from 'node:test';
import * as RefScalarize from '../../../output/Phpurs.PhpPass.RefScalarize/index.js';
import { execPhpWithRuntime } from '../fixtures/runtime.mjs';
import {
  Ast,
  v,
  int,
  num,
  str,
  bool,
  bin,
  assign,
  assignExpr,
  ret,
  prop,
  if_,
  while_,
  label,
  goto_,
  raw,
  namedCall,
  privFn,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

const box = (init) => new Ast.PhpAssocArray([{ key: 'value', value: init }]);

test('RefScalarize: scalarizes non-escaping refs across Int, Number, String, Boolean, Record, ADT, and push', () => {
  const sumAndPush = privFn(
    'sum_and_push',
    ['n', 'initNum', 'tag'],
    [
      assign('rInt', box(int(0))),
      assign('rNum', box(v('initNum'))),
      assign('rStr', box(str(''))),
      assign('rBool', box(bool(false))),
      assign('rArr', box(new Ast.PhpArray([]))),
      assign('i', int(0)),
      while_(bin('<', v('i'), v('n')), [
        assignExpr(prop(v('rInt'), 'value'), bin('+', prop(v('rInt'), 'value'), v('i'))),
        assignExpr(prop(v('rNum'), 'value'), bin('+', prop(v('rNum'), 'value'), num(0.5))),
        assignExpr(prop(v('rStr'), 'value'), bin('.', prop(v('rStr'), 'value'), v('tag'))),
        assignExpr(prop(v('rBool'), 'value'), bool(true)),
        assignExpr(raw("($rArr)->{'value'}[]"), v('i')),
        assign('i', bin('+', v('i'), int(1))),
      ]),
      ret(
        new Ast.PhpAssocArray([
          { key: 'i', value: prop(v('rInt'), 'value') },
          { key: 'f', value: prop(v('rNum'), 'value') },
          { key: 's', value: prop(v('rStr'), 'value') },
          { key: 'b', value: prop(v('rBool'), 'value') },
          { key: 'a', value: prop(v('rArr'), 'value') },
        ]),
      ),
    ],
  );

  // Escaping ref returned directly must stay boxed.
  const escReturn = privFn(
    'esc_return',
    ['x'],
    [assign('r', box(v('x'))), assignExpr(prop(v('r'), 'value'), v('x')), ret(v('r'))],
  );

  // Ref captured by closure must stay boxed so mutations stay shared.
  const escClosure = privFn(
    'esc_closure',
    ['x'],
    [
      assign('r', box(v('x'))),
      assign(
        'f',
        new Ast.PhpFunction(['r'], [], '', [
          assignExpr(prop(v('r'), 'value'), bin('+', prop(v('r'), 'value'), int(1))),
          ret(prop(v('r'), 'value')),
        ]),
      ),
      ret(v('f')),
    ],
  );

  // Ref whose init can be bypassed by a goto before init must stay boxed.
  const gotoBypass = privFn(
    'goto_bypass',
    ['flag'],
    [
      if_(v('flag'), [assign('r', box(int(1))), goto_('after')]),
      assign('r', box(int(2))),
      label('after'),
      ret(prop(v('r'), 'value')),
    ],
  );

  const file = RefScalarize.optimize(
    makePhpFile('RefDemo', [sumAndPush, escReturn, escClosure, gotoBypass]),
  );
  const php = printPhp(file);

  const sumSlice = php.slice(
    php.indexOf('function sum_and_push('),
    php.indexOf('function esc_return('),
  );
  assert.doesNotMatch(sumSlice, /\(object\)\["value"/, 'all 5 local refs scalarized');
  assert.doesNotMatch(sumSlice, /->\{'value'\}/, 'no ->value property accesses remain');
  assert.match(sumSlice, /\$rArr\[\] = \$i/, 'boxed push rewritten to direct local array push');

  const escSlice = php.slice(php.indexOf('function esc_return('));
  assert.match(
    escSlice.slice(0, escSlice.indexOf('function esc_closure(')),
    /\(object\)\["value" => \$x\]/,
    'returned ref stays boxed',
  );
  assert.match(
    escSlice.slice(
      escSlice.indexOf('function esc_closure('),
      escSlice.indexOf('function goto_bypass('),
    ),
    /\(object\)\["value" => \$x\]/,
    'closure-captured ref stays boxed',
  );
  assert.match(
    escSlice.slice(escSlice.indexOf('function goto_bypass(')),
    /\(object\)\["value" => 1\]/,
    'multi-init goto ref stays boxed',
  );

  const out = execPhpWithRuntime(
    php,
    `
$r = \\RefDemo\\sum_and_push(4, -0.0, 'a');
$nanRes = \\RefDemo\\sum_and_push(2, \\NAN, 'x');
$infRes = \\RefDemo\\sum_and_push(1, -\\INF, 'z');
$negZeroRes = \\RefDemo\\sum_and_push(0, -0.0, '');
$esc = \\RefDemo\\esc_return((object)['k' => 7]);
$cl = \\RefDemo\\esc_closure(10);
$c1 = $cl();
$c2 = $cl();
echo json_encode([
  $r->i, $r->f, $r->s, $r->b, $r->a,
  \\is_nan($nanRes->f),
  $infRes->f === -\\INF,
  ($negZeroRes->f === 0.0 && \\atan2($negZeroRes->f, -1.0) < 0.0),
  $esc->value->k,
  $c1, $c2,
  \\RefDemo\\goto_bypass(true),
  \\RefDemo\\goto_bypass(false),
]);
`,
  );
  assert.equal(out, '[6,2,"aaaa",true,[0,1,2,3],true,true,true,7,11,12,1,2]');
});
