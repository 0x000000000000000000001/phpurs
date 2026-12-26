// Regression tests for Phpurs.PhpPass.ScalarInduction:
// - Closed-form lowering for ===, <=, <, >=, > exits; LinearAdd/Sub, ArithSeries, LastWrite
// - FilteredSeries closed form for mod m === r with edge-case and overflow fallback parity
// - End-to-end BranchClean -> PropPromote -> ScalarInduction STRef loop collapse.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import * as BranchClean from '../../../output/Phpurs.PhpPass.BranchClean/index.js';
import { buildClosedAdtMap } from '../../../output/Phpurs.PhpPass.BranchClean.TcoTemps/index.js';
import * as PropPromote from '../../../output/Phpurs.PhpPass.PropPromote/index.js';
import * as ScalarInduction from '../../../output/Phpurs.PhpPass.ScalarInduction/index.js';
import { execPhpWithRuntime, withRuntime } from '../fixtures/runtime.mjs';
import {
  Ast,
  v,
  int,
  bin,
  assign,
  assignExpr,
  ret,
  prop,
  if_,
  label,
  goto_,
  privFn,
  makePhpFile,
  printPhp,
} from '../fixtures/php-ast-builders.mjs';

test('ScalarInduction: exits, linear/series/last-write rules, and overflow/float/sign fallbacks', () => {
  const downLe = privFn(
    'down_le',
    ['n', 'delta', 'acc'],
    [
      assign('dec', int(100)),
      assign('ser', int(0)),
      assign('last', int(-1)),
      label('tco_loop_0'),
      if_(bin('<=', v('n'), int(0)), [
        ret(new Ast.PhpArray([v('acc'), v('dec'), v('ser'), v('last'), v('n')])),
      ]),
      assign('acc', bin('+', v('acc'), v('delta'))),
      assign('dec', bin('-', v('dec'), int(1))),
      assign('ser', bin('+', v('ser'), v('n'))),
      assign('last', bin('+', bin('*', v('n'), int(3)), int(1))),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const downLt = privFn(
    'down_lt',
    ['n', 'b'],
    [
      assign('sum', int(0)),
      label('tco_loop_0'),
      if_(bin('<', v('n'), v('b')), [ret(new Ast.PhpArray([v('sum'), v('n')]))]),
      assign('sum', bin('+', v('sum'), v('n'))),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const upGe = privFn(
    'up_ge',
    ['i', 'hi', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('>=', v('i'), v('hi')), [ret(new Ast.PhpArray([v('acc'), v('i')]))]),
      assign('acc', bin('-', v('acc'), v('i'))),
      assign('i', bin('+', v('i'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const upGt = privFn(
    'up_gt',
    ['i', 'hi'],
    [
      assign('cnt', int(0)),
      label('tco_loop_0'),
      if_(bin('>', v('i'), v('hi')), [ret(new Ast.PhpArray([v('cnt'), v('i')]))]),
      assign('cnt', bin('+', v('cnt'), int(1))),
      assign('i', bin('+', v('i'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const linearOv = privFn(
    'linear_ov',
    ['n', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('===', v('n'), int(0)), [ret(v('acc'))]),
      assign('acc', bin('+', v('acc'), int(1))),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const decls = [downLe, downLt, upGe, upGt, linearOv];
  const origFile = makePhpFile('SiOrig', decls);
  const optFile = ScalarInduction.optimize(makePhpFile('SiOpt', decls));

  const phpOpt = printPhp(optFile);
  assert.match(phpOpt, /\$__si_k_0/);

  const combined = `${printPhp(origFile)}\n${phpOpt.replace(/^<\?php\s*/m, '')}`;
  const out = execPhpWithRuntime(
    combined,
    `
    $cases = [
      ['down_le', [0, 5, 10]],
      ['down_le', [-3, 5, 10]],
      ['down_le', [1, 7, 10]],
      ['down_le', [10, 7, 10]],
      ['down_le', [11, -3, 10]],
      ['down_le', [4.0, 2, 1]],
      ['down_lt', [0, 0]],
      ['down_lt', [5, 2]],
      ['down_lt', [1, 2]],
      ['up_ge', [0, 10, 100]],
      ['up_ge', [0, 11, 100]],
      ['up_ge', [-3, 4, 10]],
      ['up_ge', [5, 5, 10]],
      ['up_gt', [2, 2]],
      ['up_gt', [2, 6]],
      ['up_gt', [7, 6]],
      ['linear_ov', [5, PHP_INT_MAX]],
      ['linear_ov', [5, PHP_INT_MAX - 2]],
      ['linear_ov', [5, 10]],
    ];
    foreach ($cases as [$fn, $args]) {
      $a = ("\\\\SiOrig\\\\$fn")(...$args);
      $b = ("\\\\SiOpt\\\\$fn")(...$args);
      if ($a !== $b) {
        fwrite(STDERR, "Mismatch for $fn(" . json_encode($args) . "): orig=" . json_encode($a) . " opt=" . json_encode($b) . "\\n");
        exit(1);
      }
    }
    echo "ALL_MATCH";`,
  );
  assert.equal(out, 'ALL_MATCH');
});

test('ScalarInduction FilteredSeries: direct AST parity on edge cases and overflow fallbacks', () => {
  const filtSum = privFn(
    'filt_sum',
    ['lo', 'hi', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('<', v('hi'), v('lo')), [ret(v('acc'))]),
      if_(bin('===', bin('%', v('hi'), int(5)), int(3)), [
        assign('acc', bin('+', v('acc'), v('hi'))),
        assign('hi', bin('-', v('hi'), int(1))),
        goto_('tco_loop_0'),
      ]),
      assign('hi', bin('-', v('hi'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const orig = makePhpFile('FsOrig', [filtSum]);
  const opt = ScalarInduction.optimize(makePhpFile('FsOpt', [filtSum]));
  const phpOrig = printPhp(orig);
  const phpOpt = printPhp(opt);
  assert.match(phpOpt, /__si_f0_fst_0/);

  const out = execPhpWithRuntime(
    `${phpOrig}\n${phpOpt.replace(/^<\?php\s*/m, '')}`,
    `
    $cases = [
      [1, 0, 10],
      [1, 1, 10],
      [1, 2, 10],
      [1, 3, 10],
      [0, 50, 0],
      [4, 53, 7],
      [-10, 15, 0],
      [1, 10, PHP_INT_MAX - 5],
      [1, 10.0, 0],
    ];
    foreach ($cases as $args) {
      $a = \\FsOrig\\filt_sum(...$args);
      $b = \\FsOpt\\filt_sum(...$args);
      if ($a !== $b) {
        fwrite(STDERR, "Mismatch for " . json_encode($args) . ": $a vs $b\\n");
        exit(1);
      }
    }
    echo "PARITY_OK";`,
  );
  assert.equal(out, 'PARITY_OK');
});

test('Pipeline: BranchClean -> PropPromote -> ScalarInduction collapses STRef modify loop to O(1)', () => {
  const refLoop = privFn(
    'ref_modify',
    ['ref', 'n'],
    [
      goto_('tco_eff_loop_0'),
      label('tco_eff_loop_0'),
      if_(bin('<=', v('n'), int(0)), [ret(prop(v('ref'), 'value'))]),
      assignExpr(prop(v('ref'), 'value'), bin('+', prop(v('ref'), 'value'), int(1))),
      assign('n', bin('-', v('n'), int(1))),
      goto_('tco_eff_loop_0'),
    ],
  );

  const closedAdts = buildClosedAdtMap('PipeTest')('PipeTest_')([]);
  const f0 = makePhpFile('PipeTest', [refLoop]);
  const f1 = ScalarInduction.optimize(PropPromote.optimize(BranchClean.optimize(closedAdts)(f0)));
  const php = printPhp(f1);

  assert.doesNotMatch(php, /goto tco_eff_loop_0;\s*tco_eff_loop_0:/);
  assert.match(php, /\$__pp_ref_value/);
  assert.match(php, /\$__si_k_0/);

  const out = execPhpWithRuntime(
    php,
    `
    $r0 = (object)['value' => 5];
    $v0 = \\PipeTest\\ref_modify($r0, 0);
    $r1 = (object)['value' => 5];
    $v1 = \\PipeTest\\ref_modify($r1, 1);
    $rBig = (object)['value' => 5];
    $vBig = \\PipeTest\\ref_modify($rBig, 1000000);
    echo json_encode([$v0, $r0->value, $v1, $r1->value, $vBig, $rBig->value]);`,
  );
  assert.equal(out, '[5,5,6,6,1000005,1000005]');
});

test('ScalarInduction Int32 wrapped arithmetic: wraparound, Euclidean mod, bitmask mod, and boundary fallbacks', () => {
  const wrap32 = (e) => bin('>>', bin('<<', e, int(32)), int(32));
  const euclidMod = (x, m) => bin('%', bin('+', bin('%', x, int(m)), int(m)), int(m));

  const wrappedSum = privFn(
    'wrapped_sum',
    ['i', 'hi', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('>', v('i'), v('hi')), [ret(new Ast.PhpArray([v('acc'), v('i')]))]),
      assign('acc', wrap32(bin('+', v('acc'), v('i')))),
      assign('i', wrap32(bin('+', v('i'), int(1)))),
      goto_('tco_loop_0'),
    ],
  );

  const euclidFilt = privFn(
    'euclid_filt',
    ['lo', 'hi', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('<', v('hi'), v('lo')), [ret(v('acc'))]),
      if_(bin('===', euclidMod(v('hi'), 5), int(3)), [
        assign('acc', wrap32(bin('+', v('acc'), v('hi')))),
        assign('hi', wrap32(bin('-', v('hi'), int(1)))),
        goto_('tco_loop_0'),
      ]),
      assign('hi', wrap32(bin('-', v('hi'), int(1)))),
      goto_('tco_loop_0'),
    ],
  );

  const maskFilt = privFn(
    'mask_filt',
    ['i', 'hi', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('>=', v('i'), v('hi')), [ret(v('acc'))]),
      if_(bin('===', bin('&', v('i'), int(3)), int(1)), [
        assign('acc', wrap32(bin('+', v('acc'), v('i')))),
        assign('i', wrap32(bin('+', v('i'), int(1)))),
        goto_('tco_loop_0'),
      ]),
      assign('i', wrap32(bin('+', v('i'), int(1)))),
      goto_('tco_loop_0'),
    ],
  );

  const decls = [wrappedSum, euclidFilt, maskFilt];
  const orig = makePhpFile('WrapOrig', decls);
  const opt = ScalarInduction.optimize(makePhpFile('WrapOpt', decls));
  const phpOpt = printPhp(opt);

  assert.match(phpOpt, /\$__si_k_0/);
  assert.match(phpOpt, /__si_f0_fst_0/);
  assert.match(phpOpt, /<< 32\) >> 32/);

  const out = execPhpWithRuntime(
    `${printPhp(orig)}\n${phpOpt.replace(/^<\?php\s*/m, '')}`,
    `
    $cases = [
      ['wrapped_sum', [1, 100000, 0]],
      ['wrapped_sum', [1, 100, 2147483640]],
      ['wrapped_sum', [0, 0, -2147483648]],
      ['wrapped_sum', [5, 3, 10]],
      ['euclid_filt', [0, 100000, 0]],
      ['euclid_filt', [0, 100, 2147483640]],
      ['euclid_filt', [1, 2, 2147483648]],
      ['euclid_filt', [-10, 15, 0]],
      ['mask_filt', [0, 100000, 0]],
      ['mask_filt', [0, 64, 2147483640]],
      ['mask_filt', [2, 3, 2147483648]],
      ['mask_filt', [-8, 12, 0]],
    ];
    foreach ($cases as [$fn, $args]) {
      $a = ("\\\\WrapOrig\\\\$fn")(...$args);
      $b = ("\\\\WrapOpt\\\\$fn")(...$args);
      if ($a !== $b) {
        fwrite(STDERR, "Mismatch for $fn(" . json_encode($args) . "): orig=" . json_encode($a) . " opt=" . json_encode($b) . "\\n");
        exit(1);
      }
    }
    echo "WRAP32_PARITY_OK";`,
  );
  assert.equal(out, 'WRAP32_PARITY_OK');
});

test('ScalarInduction Int32 compile-time overflow: simplifyAdd/simplifySub avoid 32-bit wrap and reject unreachable exits', () => {
  const wrap32 = (e) => bin('>>', bin('<<', e, int(32)), int(32));
  const INT32_MAX = 2147483647;
  const INT32_MIN = -2147483648;

  const loopMax = privFn(
    'loop_max',
    ['i', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('>', v('i'), int(INT32_MAX)), [ret(v('acc'))]),
      assign('acc', wrap32(bin('+', v('acc'), int(1)))),
      assign('i', wrap32(bin('+', v('i'), int(1)))),
      goto_('tco_loop_0'),
    ],
  );

  const loopMin = privFn(
    'loop_min',
    ['i', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('<', v('i'), int(INT32_MIN)), [ret(v('acc'))]),
      assign('acc', wrap32(bin('+', v('acc'), int(1)))),
      assign('i', wrap32(bin('-', v('i'), int(1)))),
      goto_('tco_loop_0'),
    ],
  );

  const loopMaxSafe = privFn(
    'loop_max_safe',
    ['i', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('>', v('i'), int(INT32_MAX - 1)), [ret(new Ast.PhpArray([v('acc'), v('i')]))]),
      assign('acc', wrap32(bin('+', v('acc'), int(1)))),
      assign('i', wrap32(bin('+', v('i'), int(1)))),
      goto_('tco_loop_0'),
    ],
  );

  const loopMinSafe = privFn(
    'loop_min_safe',
    ['i', 'acc'],
    [
      label('tco_loop_0'),
      if_(bin('<', v('i'), int(INT32_MIN + 1)), [ret(new Ast.PhpArray([v('acc'), v('i')]))]),
      assign('acc', wrap32(bin('+', v('acc'), int(1)))),
      assign('i', wrap32(bin('-', v('i'), int(1)))),
      goto_('tco_loop_0'),
    ],
  );

  const rawDownMax = privFn(
    'raw_down_max',
    ['i'],
    [
      assign('last', int(0)),
      label('tco_loop_0'),
      if_(bin('<=', v('i'), int(INT32_MAX)), [ret(new Ast.PhpArray([v('last'), v('i')]))]),
      assign('last', v('i')),
      assign('i', bin('-', v('i'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const rawUpMin = privFn(
    'raw_up_min',
    ['i'],
    [
      assign('last', int(0)),
      label('tco_loop_0'),
      if_(bin('>=', v('i'), int(INT32_MIN)), [ret(new Ast.PhpArray([v('last'), v('i')]))]),
      assign('last', v('i')),
      assign('i', bin('+', v('i'), int(1))),
      goto_('tco_loop_0'),
    ],
  );

  const optMax = printPhp(ScalarInduction.optimize(makePhpFile('OvMax', [loopMax])));
  assert.match(optMax, /\$__si_ivf_0 = \(2147483647 \+ 1\)/);
  assert.doesNotMatch(optMax, /\$__si_ivf_0 = -2147483648/);

  const optMin = printPhp(ScalarInduction.optimize(makePhpFile('OvMin', [loopMin])));
  assert.match(optMin, /\$__si_ivf_0 = \(-2147483648 - 1\)/);
  assert.doesNotMatch(optMin, /\$__si_ivf_0 = 2147483647/);

  // Non-terminating wrapped boundary loops must NOT short-circuit to a bogus return.
  for (const [php, call] of [
    [optMax, '\\OvMax\\loop_max(2147483645, 0);'],
    [optMin, '\\OvMin\\loop_min(-2147483645, 0);'],
  ]) {
    const res = spawnSync('php', ['-d', 'xdebug.mode=off', '-d', 'opcache.enable_cli=0'], {
      input: `${withRuntime(php)}\nnamespace {\necho ${call}\n}\n`,
      encoding: 'utf8',
      timeout: 250,
    });
    assert.equal(
      res.error?.code,
      'ETIMEDOUT',
      `expected divergence, got status=${res.status} out=${res.stdout}`,
    );
  }

  // Terminating boundary wrapped loops and 64-bit unwrapped loops preserve exact parity.
  const termDecls = [loopMaxSafe, loopMinSafe, rawDownMax, rawUpMin];
  const termOrig = makePhpFile('BoundOrig', termDecls);
  const termOpt = ScalarInduction.optimize(makePhpFile('BoundOpt', termDecls));
  const phpTermOpt = printPhp(termOpt);
  assert.match(phpTermOpt, /\$__si_ivf_0 = 2147483647/);
  assert.match(phpTermOpt, /\$__si_ivf_0 = -2147483648/);
  assert.match(phpTermOpt, /\$__si_ivl_0 = \(2147483647 \+ 1\)/);
  assert.match(phpTermOpt, /\$__si_ivl_0 = \(-2147483648 - 1\)/);

  const out = execPhpWithRuntime(
    `${printPhp(termOrig)}\n${phpTermOpt.replace(/^<\?php\s*/m, '')}`,
    `
    $cases = [
      ['loop_max_safe', [2147483645, 0]],
      ['loop_max_safe', [2147483647, 10]],
      ['loop_min_safe', [-2147483645, 0]],
      ['loop_min_safe', [-2147483648, 10]],
      ['raw_down_max', [2147483650]],
      ['raw_down_max', [2147483647]],
      ['raw_up_min', [-2147483651]],
      ['raw_up_min', [-2147483648]],
    ];
    foreach ($cases as [$fn, $args]) {
      $a = ("\\\\BoundOrig\\\\$fn")(...$args);
      $b = ("\\\\BoundOpt\\\\$fn")(...$args);
      if ($a !== $b) {
        fwrite(STDERR, "Mismatch for $fn(" . json_encode($args) . "): orig=" . json_encode($a) . " opt=" . json_encode($b) . "\\n");
        exit(1);
      }
    }
    echo "BOUND_PARITY_OK";`,
  );
  assert.equal(out, 'BOUND_PARITY_OK');
});
