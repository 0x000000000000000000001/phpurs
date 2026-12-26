<?php

namespace Demo;

// ALL IMPORTS: 
// TO REQUIRE: 
if (!\function_exists('phpurs_curry_fallback') || !\function_exists('phpurs_execute_effect') || !\function_exists('phpurs_int_div') || !\function_exists('phpurs_ref_new') || !\function_exists('phpurs_value') || !\function_exists('phpurs_record') || !\function_exists('phpurs_promise')) require_once __DIR__ . '/../runtime.php';



$GLOBALS['Prim_undefined'] = function() { throw new \Exception("undefined"); };




// Demo_loop
function majDemo_loop__phpurs_exact(int $x0_0): int {
  tco_loop_Demo_loop:;
  if (($x0_0 > 0)) {
$x0_0 = ((($x0_0 - 1) << 32) >> 32);
goto tco_loop_Demo_loop;;
};
  return 0;
}
function majDemo_loop(int $x0_0): int|\Closure {
  $__num = \func_num_args();
  if ($__num < 1) {
    $__fn = majDemo_loop(...);
    return \phpurs_curry_fallback($__fn, \func_get_args(), 1);
  }
  return majDemo_loop__phpurs_exact($x0_0);
}
$GLOBALS['Demo_loop'] = majDemo_loop__phpurs_exact(...);

