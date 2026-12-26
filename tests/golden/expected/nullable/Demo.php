<?php

namespace Demo;

// ALL IMPORTS: 
// TO REQUIRE: 
if (!\function_exists('phpurs_curry_fallback') || !\function_exists('phpurs_execute_effect') || !\function_exists('phpurs_int_div') || !\function_exists('phpurs_ref_new') || !\function_exists('phpurs_value') || !\function_exists('phpurs_record') || !\function_exists('phpurs_promise')) require_once __DIR__ . '/../runtime.php';



$GLOBALS['Prim_undefined'] = function() { throw new \Exception("undefined"); };


final class Demo_Empty { public const TAG = 'Empty'; public static $instance; public function __construct() {} }
Demo_Empty::$instance = new Demo_Empty();
final class Demo_Box { public const TAG = 'Box'; public function __construct(public int $value0) {} }

// Demo_Empty
$GLOBALS['Demo_Empty'] = \Demo\Demo_Empty::$instance;

// Demo_make
function majDemo_make__phpurs_exact(int $x0_0) {
  if (($x0_0 > -1)) {
return new \Demo\Demo_Box($x0_0);
};
  return \Demo\Demo_Empty::$instance;
}
function majDemo_make(int $x0_0) {
  $__num = \func_num_args();
  if ($__num < 1) {
    $__fn = majDemo_make(...);
    return \phpurs_curry_fallback($__fn, \func_get_args(), 1);
  }
  return majDemo_make__phpurs_exact($x0_0);
}
$GLOBALS['Demo_make'] = majDemo_make__phpurs_exact(...);

// Demo_read
function majDemo_read__phpurs_exact($x0_0): int {
  if ($x0_0 instanceof \Demo\Demo_Box) {
return ($x0_0)->{'value0'};
};
  if ($x0_0 instanceof \Demo\Demo_Empty) {
return -1;
};
  throw new \Exception("unreachable at " . __FILE__ . ":" . __LINE__);
}
function majDemo_read($x0_0): int|\Closure {
  $__num = \func_num_args();
  if ($__num < 1) {
    $__fn = majDemo_read(...);
    return \phpurs_curry_fallback($__fn, \func_get_args(), 1);
  }
  return majDemo_read__phpurs_exact($x0_0);
}
$GLOBALS['Demo_read'] = majDemo_read__phpurs_exact(...);

// Demo_score
function majDemo_score__phpurs_exact(int $x0_0): int {
  return \Demo\majDemo_read__phpurs_exact(\Demo\majDemo_make__phpurs_exact($x0_0));
}
function majDemo_score(int $x0_0): int|\Closure {
  $__num = \func_num_args();
  if ($__num < 1) {
    $__fn = majDemo_score(...);
    return \phpurs_curry_fallback($__fn, \func_get_args(), 1);
  }
  return majDemo_score__phpurs_exact($x0_0);
}
$GLOBALS['Demo_score'] = majDemo_score__phpurs_exact(...);

