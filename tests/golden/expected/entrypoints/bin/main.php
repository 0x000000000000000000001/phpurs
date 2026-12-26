<?php
$__phpursAutoload = false;
if (file_exists(__DIR__ . '/../../vendor/autoload.php')) { require_once __DIR__ . '/../../vendor/autoload.php'; $__phpursAutoload = true; }
set_exception_handler(function($e) use (&$__phpursAutoload) {
  $msg = $e->getMessage();
  echo 'FATAL: ' . $msg . "\n";
  if ($e instanceof \Error && preg_match('/^(?:Class|Interface|Trait) "([^"]+)" not found$|^Call to undefined function ([^(]+)\(\)$/', $msg, $m)) {
    $sym = $m[1] !== '' ? $m[1] : $m[2];
    if (!$__phpursAutoload) {
      echo "Hint: Composer autoload was not loaded. Run `composer install` (or pass `--autoload-path <path>` to phpurs) if `{$sym}` comes from a Composer package.\n";
    } elseif (str_starts_with($sym, 'Amp\\') || str_starts_with($sym, 'Revolt\\')) {
      echo "Hint: `{$sym}` was not found in the loaded Composer autoloader. Install the required Amp/Revolt package with `composer require`.\n";
    } else {
      echo "Hint: `{$sym}` was not found in the loaded Composer autoloader. Install the missing package with `composer require` and run `composer dump-autoload`.\n";
    }
  }
  echo $e->getTraceAsString() . "\n";
  $GLOBALS['__phpurs_fatal_exit'] = true;
  exit(1);
});
require_once __DIR__ . '/../[object Object]/index.php';
$GLOBALS['Demo_main']();
if (class_exists('\\Revolt\\EventLoop')) { \Revolt\EventLoop::run(); }
elseif (class_exists('\\PhpursEventLoop', false)) { \PhpursEventLoop::run(); }
if (function_exists('\\Node\\Process\\getExitCodeImpl') && ($__phpursExit = \Node\Process\getExitCodeImpl()) !== null) { exit($__phpursExit); }
