-- | PHP runtime templates for root ABI helpers, FFI value/record conversion,
-- | foreign closure adaptation and Promise/Aff thenable bridges. Placeholders
-- | (`__...__`) are substituted once in `Phpurs.Printer.Runtime`.
module Phpurs.Printer.RuntimeBoundary
  ( adaptFnHelper
  , conversionHelpers
  , promiseHelpers
  , rootHelpers
  ) where

import Prelude

-- | Global ABI helpers shared by every module. Generated calls use the fully
-- | qualified names (`\phpurs_*`); the runtime itself is emitted once.
rootHelpers :: String
rootHelpers =
  """if (!defined('PHPURS_ROOT')) { define('PHPURS_ROOT', __DIR__); }
if (!defined('PHPURS_ABI_VERSION')) { define('PHPURS_ABI_VERSION', 1); }
if (!function_exists('__ROOT__')) {
  function __ROOT__(): string { return PHPURS_ROOT; }
}
if (!function_exists('__ABI_VERSION__')) {
  function __ABI_VERSION__(): int { return PHPURS_ABI_VERSION; }
}
if (!function_exists('__VARIANT_TAG__')) {
  function __VARIANT_TAG__($value) { return \property_exists($value, 'tag') ? $value->tag : $value::TAG; }
}
if (!function_exists('__VARIANT_VALUE__')) {
  function __VARIANT_VALUE__($value, int $index) { $field = 'value' . $index; return $value->$field; }
}
if (!function_exists('__RECORD_GET__')) {
  function __RECORD_GET__($record, string $key) { return $record->$key; }
}
if (!function_exists('__AFF_FROM_OP__')) {
  function __AFF_FROM_OP__($operation) {
    return new \__THENABLE__(function($resolve, $reject) use ($operation) {
      return $operation($resolve, $reject);
    });
  }
}
if (!function_exists('__NON_CANCELLABLE__')) {
  function __NON_CANCELLABLE__() { return function() {}; }
}
if (!function_exists('__APPLY__')) {
  function __APPLY__($fn, array $args) {
    if (!\is_callable($fn)) { throw new \TypeError('__APPLY__: expected a callable'); }
    $closure = \Closure::fromCallable($fn);
    $ref = new \ReflectionFunction($closure);
    $expected = $ref->getNumberOfParameters();
    if (!$ref->isVariadic() && $expected !== \count($args)) {
      throw new \TypeError('__APPLY__: expected ' . $expected . ' arguments, got ' . \count($args));
    }
    return $closure(...$args);
  }
}

"""

-- | FFI boundary conversion helpers. `value` follows the shape of the PHP
-- | value (lists stay lists, associative arrays become records); `record`
-- | forces the root to be a record. The map helpers adapt Effect and Promise
-- | results so plain PHP arrays can stay in FFI source files.
conversionHelpers :: String
conversionHelpers = valueRecordHelpers <> boundaryMapHelpers

valueRecordHelpers :: String
valueRecordHelpers =
  """if (!\function_exists('__VALUE__')) {
  function __VALUE__($value) {
    if (\is_object($value) || !\is_array($value)) {
      return $value;
    }
    if (\array_is_list($value)) {
      $result = [];
      foreach ($value as $item) {
        $result[] = __VALUE__($item);
      }
      return $result;
    }
    $result = new \stdClass();
    foreach ($value as $key => $item) {
      $result->{$key} = __VALUE__($item);
    }
    return $result;
  }
  function __RECORD__($value) {
    if (\is_object($value) || !\is_array($value)) {
      return $value;
    }
    $result = new \stdClass();
    foreach ($value as $key => $item) {
      $result->{$key} = __VALUE__($item);
    }
    return $result;
  }
"""

boundaryMapHelpers :: String
boundaryMapHelpers =
  """  function __PROMISE_MAP__($promise, $map) {
    if (\class_exists('PhpursPromise', false) && $promise instanceof \PhpursPromise) {
      $mapped = new \PhpursPromise();
      $promise->then(function($value) use ($mapped, $map) {
        $mapped->resolve($map($value));
      }, [$mapped, 'reject']);
      return $mapped;
    }
    return new \__THENABLE__(function($resolve, $reject) use ($promise, $map) {
      $promise->then(function($value) use ($resolve, $map) {
        return $resolve($map($value));
      }, $reject);
    });
  }
  function __EFFECT_MAP__($effect, $map) {
    return function(...$args) use ($effect, $map) {
      $value = \is_callable($effect) ? $effect(...$args) : $effect;
      return $map($value);
    };
  }
}
"""

adaptFnHelper :: String
adaptFnHelper =
  """if (!\function_exists('__ADAPT_FN__')) {
  function __ADAPT_FN__($fn, int $arity = 0) {
    if (!($fn instanceof \Closure)) { return $fn; }
    static $cache = null;
    $cache ??= new \WeakMap();
    $cached = $cache[$fn] ?? null;
    if ($cached !== null && isset($cached[$arity])) { return $cached[$arity]; }
    $ref = new \ReflectionFunction($fn);
    $n = $ref->isVariadic() ? 0 : $ref->getNumberOfParameters();
    $req = $ref->isVariadic() ? 0 : $ref->getNumberOfRequiredParameters();
    if ($ref->isVariadic() || $n <= 0 || ($arity > 0 && $n >= $arity && $req <= 1)) {
      $entry = $cached ?? [];
      $entry[$arity] = $fn;
      $cache[$fn] = $entry;
      return $fn;
    }
    $adapted = static function(...$args) use ($fn, $n, $req) {
      $argc = \count($args);
      if ($argc === 0) { return $fn(); }
      if ($argc < $req) { return __CURRY__($fn, $args, $req); }
      if ($argc <= $n) {
        $res = $fn(...$args);
        return $res instanceof \Closure ? __ADAPT_FN__($res) : $res;
      }
      $res = $fn(...\array_slice($args, 0, $n));
      $rest = \array_slice($args, $n);
      while ($rest !== [] && $res instanceof \Closure) {
        $rref = new \ReflectionFunction($res);
        $rn = $rref->isVariadic() ? \count($rest) : $rref->getNumberOfParameters();
        if ($rn <= 0 || \count($rest) <= $rn) {
          $res = $res(...$rest);
          $rest = [];
        } else {
          $res = $res(...\array_slice($rest, 0, $rn));
          $rest = \array_slice($rest, $rn);
        }
      }
      return $res instanceof \Closure ? __ADAPT_FN__($res) : $res;
    };
    $entry = $cached ?? [];
    $entry[$arity] = $adapted;
    $cache[$fn] = $entry;
    return $adapted;
  }
}
"""

-- | The Aff bridge calls `then` on the returned value. Keeping the shape in
-- | one place avoids hand-built `(object)['then' => ...]` literals in FFI code.
promiseHelpers :: String
promiseHelpers =
  """if (!\class_exists('__THENABLE__')) {
  class __THENABLE__ extends \stdClass {
    public $executor;
    public function __construct($executor) {
      $this->executor = $executor;
    }
    public function then($resolve, $reject) {
      return ($this->executor)($resolve, $reject);
    }
  }
}
if (!\function_exists('__PROMISE__')) {
  function __PROMISE__($executor) {
    return new \__THENABLE__($executor);
  }
}
"""
