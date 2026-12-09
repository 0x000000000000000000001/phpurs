import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { Just, Nothing } from '../../../output/Data.Maybe/index.js';
import { empty, fromFoldable } from '../../../output/Data.Map/index.js';
import { foldableArray } from '../../../output/Data.Foldable/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { genForeignModule } from '../../../output/Phpurs.GenNativeForeign/index.js';
import { printPhpFile } from '../../../output/Phpurs.Printer/index.js';
import { withRuntime } from '../fixtures/runtime.mjs';

const int = T.Int.value;
const a = new T.TypeVar('a');
const b = new T.TypeVar('b');
const c = new T.TypeVar('c');
const record = new T.Record(new T.Row([new Tuple('value', int)], Nothing.value));
const effect = new T.ADT('Effect.Effect', ['Effect', 'Effect'], [record]);
const effectCurriedFn = new T.ADT(
  'Effect.Effect',
  ['Effect', 'Effect'],
  [new T.Func([int], new T.Func([int], int))],
);
const effectUncurriedFn = new T.ADT(
  'Effect.Effect',
  ['Effect', 'Effect'],
  [new T.Func([int, int], int)],
);
const promise = new T.ADT('Promise.Internal.Promise', ['Promise', 'Internal', 'Promise'], [record]);
const compose = new T.ForAll(
  ['a', 'b', 'c'],
  new T.Func([new T.Func([b], c), new T.Func([a], b), a], c),
);
const bindings = fromFoldable(T.ordIdent)(foldableArray)(
  [
    ['compose', compose],
    ['record', new T.Func([int, int], record)],
    ['any', new T.Func([int], T.Any.value)],
    ['anyFunction', new T.Func([int], T.Any.value)],
    ['effect', new T.Func([int], effect)],
    ['curriedCallback', effectCurriedFn],
    ['uncurriedCallback', effectUncurriedFn],
    ['dualAbiCallback', new T.Func([int], new T.Func([int], new T.Func([int], int)))],
    ['promise', new T.Func([int], promise)],
  ].map(([name, type]) => new Tuple(name, new Just(type))),
);
const ffi = genForeignModule({
  moduleName: 'Foreign.Apply',
  bindings,
  source: `<?php
$exports['compose'] = function($f, $g, $a) {
  $GLOBALS['compose_calls']++;
  return $f($g($a));
};
$exports['record'] = function($a, $b) {
  $GLOBALS['record_calls']++;
  return ['value' => $a + $b];
};
$exports['any'] = function($value) { return ['value' => $value]; };
$exports['anyFunction'] = function($value) { return fn($other) => $value + $other; };
$exports['effect'] = function($value) {
  $GLOBALS['effect_calls']++;
  return function() use ($value) {
    $GLOBALS['effect_runs']++;
    return ['value' => $value];
  };
};
$exports['curriedCallback'] = function() {
  return function($a) {
    return function($b) use ($a) { return $a * 10 + $b; };
  };
};
$exports['uncurriedCallback'] = function() {
  return function($a, $b) { return $a * 10 + $b; };
};
$exports['dualAbiCallback'] = function($scale) {
  static $cached = null;
  if ($cached === null) {
    $cached = static function($a, $b = null) use ($scale) {
      if (\\func_num_args() < 2) {
        return static function($b) use ($scale, $a) { return $a * $scale + $b; };
      }
      return $a * $scale + $b;
    };
    $GLOBALS['dual_abi_raw'] = $cached;
  }
  return $cached;
};
$exports['promise'] = function($value) {
  $GLOBALS['promise_calls']++;
  return \\phpurs_promise(function($resolve, $reject) use ($value) {
    $resolve(['value' => $value])();
  });
};
`,
});
assert.deepEqual(ffi.errors, []);
const file = {
  namespace: ['Foreign', 'Apply'],
  imports: [],
  decls: [],
  rawDecls: [],
  arities: empty,
};

function run(body) {
  const code = `<?php
namespace {
  function check($condition, $message) {
    if (!$condition) throw new \\Exception($message);
  }
}
${printPhpFile(true)(ffi.code)(ffi.arities)(file)}
namespace Foreign\\Apply {
${body}
  echo "Done\\n";
}
`;
  const result = spawnSync('php', ['-d', 'opcache.enable_cli=0'], {
    input: withRuntime(code),
    encoding: 'utf8',
    timeout: 10000,
  });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.equal(result.stderr, '');
  assert.equal(result.stdout, 'Done\n');
}

test('foreign polymorphic results retain partial, saturated and excess arguments', () => {
  run(`
  $compose = $GLOBALS['Foreign_Apply_compose'];
  $GLOBALS['compose_calls'] = 0;
  $f = fn($x) => fn($y) => $x + $y;
  $g = fn($x) => $x * 2;
  $partial = $compose($f);
  $partial2 = $partial($g);
  check($GLOBALS['compose_calls'] === 0, 'partial applications must not invoke FFI');
  $returned = $partial2(3);
  check($returned instanceof \\Closure && $returned(4) === 10, 'saturated returned function');
  check($GLOBALS['compose_calls'] === 1, 'saturated FFI called once');
  check($compose($f, $g, 3, 4) === 10, 'fourth argument reaches returned function');
  check($GLOBALS['compose_calls'] === 2, 'over-applied FFI called once');
  check($partial($g, 3, 4) === 10, 'partial followed by excess arguments');
  check($GLOBALS['compose_calls'] === 3, 'partial over-application invokes FFI once');
  $twoMore = fn($x) => fn($y, $z) => $x + $y + $z;
  check($compose($twoMore, $g, 3, 4, 5) === 15, 'all excess arguments are forwarded');
  check($GLOBALS['compose_calls'] === 4, 'multiple excess arguments invoke FFI once');
  $GLOBALS['returned_effect_runs'] = 0;
  $effectResult = fn($x) => fn($y) => function() use ($x, $y) {
    $GLOBALS['returned_effect_runs']++;
    return $x + $y;
  };
  $action = $compose($effectResult, $g, 3, 4);
  check($GLOBALS['returned_effect_runs'] === 0, 'surplus returns Effect without forcing it');
  check($action() === 10 && $GLOBALS['returned_effect_runs'] === 1, 'returned Effect executes once');
  check($GLOBALS['compose_calls'] === 5, 'returned Effect does not repeat FFI call');
  `);
});

test('foreign function results preserve record, Any, Effect and Promise adaptation', () => {
  run(`
  $GLOBALS['record_calls'] = 0;
  $partial = $GLOBALS['Foreign_Apply_record'](20);
  check($GLOBALS['record_calls'] === 0, 'partial record function stays lazy');
  $record = $partial(22);
  check($record instanceof \\stdClass && $record->value === 42, 'record return adapted');
  check($GLOBALS['record_calls'] === 1, 'record FFI invoked once');
  $any = $GLOBALS['Foreign_Apply_any'](42);
  check($any instanceof \\stdClass && $any->value === 42, 'Any return adapted');
  check($GLOBALS['Foreign_Apply_anyFunction'](20, 22) === 42, 'Any adaptation preserves a callable for surplus');
  $GLOBALS['effect_calls'] = 0;
  $GLOBALS['effect_runs'] = 0;
  $effect = $GLOBALS['Foreign_Apply_effect'](42);
  check($GLOBALS['effect_calls'] === 1 && $GLOBALS['effect_runs'] === 0, 'Effect is not forced by wrapper');
  $value = $effect();
  check($value instanceof \\stdClass && $value->value === 42, 'Effect payload adapted');
  check($GLOBALS['effect_runs'] === 1, 'Effect executes once');
  $GLOBALS['promise_calls'] = 0;
  $captured = null;
  $GLOBALS['Foreign_Apply_promise'](42)->then(function($value) use (&$captured) {
    $captured = $value;
    return function() {};
  }, null);
  check($captured instanceof \\stdClass && $captured->value === 42, 'Promise payload adapted');
  check($GLOBALS['promise_calls'] === 1, 'Promise FFI invoked once');
  $curried = $GLOBALS['Foreign_Apply_curriedCallback']();
  check($curried instanceof \\Closure, 'curried FFI callback retains Closure contract');
  check($curried(4, 2) === 42, 'curried FFI callback handles multi-arg calls');
  check($curried(4)(2) === 42, 'curried FFI callback handles staged curried calls');
  $uncurried = $GLOBALS['Foreign_Apply_uncurriedCallback']();
  check($uncurried instanceof \\Closure, 'uncurried FFI callback retains Closure contract');
  check($uncurried(4, 2) === 42, 'uncurried FFI callback handles multi-arg calls');
  check($uncurried(4)(2) === 42, 'uncurried FFI callback handles partial curried calls');
  $dual = $GLOBALS['Foreign_Apply_dualAbiCallback'](10);
  check($dual === $GLOBALS['dual_abi_raw'], 'dual-ABI FFI closure preserves exact Closure identity without wrapper');
  check($dual(4, 2) === 42, 'dual-ABI FFI closure handles multi-arg calls');
  check($dual(4)(2) === 42, 'dual-ABI FFI closure handles curried calls');
  `);
});
