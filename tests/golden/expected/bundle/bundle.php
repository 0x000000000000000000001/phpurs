<?php

namespace {
if (!defined('PHPURS_ROOT')) { define('PHPURS_ROOT', __DIR__); }
if (!defined('PHPURS_ABI_VERSION')) { define('PHPURS_ABI_VERSION', 1); }
if (!function_exists('phpurs_root')) {
  function phpurs_root(): string { return PHPURS_ROOT; }
}
if (!function_exists('phpurs_abi_version')) {
  function phpurs_abi_version(): int { return PHPURS_ABI_VERSION; }
}
if (!function_exists('phpurs_variant_tag')) {
  function phpurs_variant_tag($value) { return \property_exists($value, 'tag') ? $value->tag : $value::TAG; }
}
if (!function_exists('phpurs_variant_value')) {
  function phpurs_variant_value($value, int $index) { $field = 'value' . $index; return $value->$field; }
}
if (!function_exists('phpurs_record_get')) {
  function phpurs_record_get($record, string $key) { return $record->$key; }
}
if (!function_exists('phpurs_aff_from_operation')) {
  function phpurs_aff_from_operation($operation) {
    return new \PhpursThenable(function($resolve, $reject) use ($operation) {
      return $operation($resolve, $reject);
    });
  }
}
if (!function_exists('phpurs_non_cancellable')) {
  function phpurs_non_cancellable() { return function() {}; }
}
if (!function_exists('phpurs_apply')) {
  function phpurs_apply($fn, array $args) {
    if (!\is_callable($fn)) { throw new \TypeError('phpurs_apply: expected a callable'); }
    $closure = \Closure::fromCallable($fn);
    $ref = new \ReflectionFunction($closure);
    $expected = $ref->getNumberOfParameters();
    if (!$ref->isVariadic() && $expected !== \count($args)) {
      throw new \TypeError('phpurs_apply: expected ' . $expected . ' arguments, got ' . \count($args));
    }
    return $closure(...$args);
  }
}

if (!\function_exists('phpurs_curry_fallback')) {
  function phpurs_curry_fallback($fn, $args, $expected) {
    $missing = $expected - \count($args);
    if ($missing === 1) {
      return function($a) use ($fn, $args, $expected) {
        $num = \func_num_args();
        if ($num > 1) {
          $merged = \array_merge($args, \func_get_args());
          $res = $fn(...\array_slice($merged, 0, $expected));
          return $res(...\array_slice($merged, $expected));
        }
        $args[] = $a;
        return $fn(...$args);
      };
    }
    if ($missing === 2) {
      return function($a, $b = null) use ($fn, $args, $expected) {
        $num = \func_num_args();
        if ($num === 1) { $args[] = $a; return phpurs_curry_fallback($fn, $args, $expected); }
        if ($num > 2) {
          $merged = \array_merge($args, \func_get_args());
          $res = $fn(...\array_slice($merged, 0, $expected));
          return $res(...\array_slice($merged, $expected));
        }
        $args[] = $a; $args[] = $b;
        return $fn(...$args);
      };
    }
    if ($missing === 3) {
      return function($a, $b = null, $c = null) use ($fn, $args, $expected) {
        $num = \func_num_args();
        if ($num === 1) { $args[] = $a; return phpurs_curry_fallback($fn, $args, $expected); }
        if ($num === 2) { $args[] = $a; $args[] = $b; return phpurs_curry_fallback($fn, $args, $expected); }
        if ($num > 3) {
          $merged = \array_merge($args, \func_get_args());
          $res = $fn(...\array_slice($merged, 0, $expected));
          return $res(...\array_slice($merged, $expected));
        }
        $args[] = $a; $args[] = $b; $args[] = $c;
        return $fn(...$args);
      };
    }
    if ($missing === 4) {
      return function($a, $b = null, $c = null, $d = null) use ($fn, $args, $expected) {
        $num = \func_num_args();
        if ($num === 1) { $args[] = $a; return phpurs_curry_fallback($fn, $args, $expected); }
        if ($num === 2) { $args[] = $a; $args[] = $b; return phpurs_curry_fallback($fn, $args, $expected); }
        if ($num === 3) { $args[] = $a; $args[] = $b; $args[] = $c; return phpurs_curry_fallback($fn, $args, $expected); }
        if ($num > 4) {
          $merged = \array_merge($args, \func_get_args());
          $res = $fn(...\array_slice($merged, 0, $expected));
          return $res(...\array_slice($merged, $expected));
        }
        $args[] = $a; $args[] = $b; $args[] = $c; $args[] = $d;
        return $fn(...$args);
      };
    }
    return function(...$more) use ($fn, $args, $expected) {
      $merged = \array_merge($args, $more);
      if (\count($merged) >= $expected) {
        $res = $fn(...\array_slice($merged, 0, $expected));
        if (\count($merged) > $expected) {
          return $res(...\array_slice($merged, $expected));
        }
        return $res;
      }
      return phpurs_curry_fallback($fn, $merged, $expected);
    };
  }
}
if (!\function_exists('phpurs_execute_effect')) {
  function phpurs_execute_effect($val) {
    if (\is_callable($val)) {
      return $val($GLOBALS['Data_Unit_unit']);
    }
    return $val;
  }
}
if (!\function_exists('phpurs_int_div')) {
  function phpurs_int_div($x, $y): int {
    $x = ($x << 32) >> 32;
    $y = ($y << 32) >> 32;
    if ($y === 0) {
      return 0;
    }
    $q = \intdiv($x, $y);
    if ($x % $y < 0) {
      $q += $y > 0 ? -1 : 1;
    }
    return ($q << 32) >> 32;
  }
  function phpurs_int_mod($x, $y): int {
    $x = ($x << 32) >> 32;
    $y = ($y << 32) >> 32;
    if ($y === 0) {
      return 0;
    }
    $yy = $y < 0 ? -$y : $y;
    return (($x % $yy) + $yy) % $yy;
  }
}
if (!\function_exists('phpurs_ref_new')) {
  function phpurs_ref_new($value) {
    return (object)['value' => $value];
  }
  function phpurs_ref_read($ref) {
    return $ref->value;
  }
  function phpurs_ref_write($ref, $value) {
    $ref->value = $value;
    return null;
  }
}
if (!\function_exists('phpurs_value')) {
  function phpurs_value($value) {
    if (\is_object($value) || !\is_array($value)) {
      return $value;
    }
    if (\array_is_list($value)) {
      $result = [];
      foreach ($value as $item) {
        $result[] = phpurs_value($item);
      }
      return $result;
    }
    $result = new \stdClass();
    foreach ($value as $key => $item) {
      $result->{$key} = phpurs_value($item);
    }
    return $result;
  }
  function phpurs_record($value) {
    if (\is_object($value) || !\is_array($value)) {
      return $value;
    }
    $result = new \stdClass();
    foreach ($value as $key => $item) {
      $result->{$key} = phpurs_value($item);
    }
    return $result;
  }
  function phpurs_promise_map($promise, $map) {
    if (\class_exists('PhpursPromise', false) && $promise instanceof \PhpursPromise) {
      $mapped = new \PhpursPromise();
      $promise->then(function($value) use ($mapped, $map) {
        $mapped->resolve($map($value));
      }, [$mapped, 'reject']);
      return $mapped;
    }
    return new \PhpursThenable(function($resolve, $reject) use ($promise, $map) {
      $promise->then(function($value) use ($resolve, $map) {
        return $resolve($map($value));
      }, $reject);
    });
  }
  function phpurs_effect_map($effect, $map) {
    return function(...$args) use ($effect, $map) {
      $value = \is_callable($effect) ? $effect(...$args) : $effect;
      return $map($value);
    };
  }
}
if (!\function_exists('phpurs_adapt_fn')) {
  function phpurs_adapt_fn($fn, int $arity = 0) {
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
      if ($argc < $req) { return phpurs_curry_fallback($fn, $args, $req); }
      if ($argc <= $n) {
        $res = $fn(...$args);
        return $res instanceof \Closure ? phpurs_adapt_fn($res) : $res;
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
      return $res instanceof \Closure ? phpurs_adapt_fn($res) : $res;
    };
    $entry = $cached ?? [];
    $entry[$arity] = $adapted;
    $cache[$fn] = $entry;
    return $adapted;
  }
}
if (!\class_exists('PhpursThenable')) {
  class PhpursThenable extends \stdClass {
    public $executor;
    public function __construct($executor) {
      $this->executor = $executor;
    }
    public function then($resolve, $reject) {
      return ($this->executor)($resolve, $reject);
    }
  }
}
if (!\function_exists('phpurs_promise')) {
  function phpurs_promise($executor) {
    return new \PhpursThenable($executor);
  }
}
if (!\class_exists('PhpursExport')) {
  #[\Attribute(\Attribute::TARGET_ALL)]
  final class PhpursExport {
    public function __construct(public string $name) {}
  }
}
if (!\class_exists('PhpursCancelToken')) {
  final class PhpursCancelToken {
    private bool $cancelled = false;
    private $reason = null;
    private array $listeners = [];
    private int $nextId = 0;
    private $ampDeferred = null;

    public function isCancelled(): bool { return $this->cancelled; }
    public function getReason() { return $this->reason; }

    public function throwIfCancelled(): void {
      if ($this->cancelled) {
        throw ($this->reason instanceof \Throwable)
          ? $this->reason
          : new \RuntimeException((string) ($this->reason ?? 'Cancelled'));
      }
    }

    public function onCancel(callable $callback): string {
      if ($this->cancelled) {
        try { $callback($this->reason); } catch (\Throwable $_) {}
        return '';
      }
      $id = (string) (++$this->nextId);
      $this->listeners[$id] = $callback;
      return $id;
    }

    public function offCancel(string $id): void {
      unset($this->listeners[$id]);
    }

    public function cancel($reason = null): void {
      if ($this->cancelled) { return; }
      $this->cancelled = true;
      $this->reason = $reason;
      $listeners = $this->listeners;
      $this->listeners = [];
      if ($this->ampDeferred !== null) {
        $ex = ($reason instanceof \Throwable) ? $reason : null;
        try { $this->ampDeferred->cancel($ex); } catch (\Throwable $_) {}
      }
      foreach ($listeners as $cb) {
        try { $cb($reason); } catch (\Throwable $_) {}
      }
    }

    public function toAmp() {
      if (!\class_exists(\Amp\DeferredCancellation::class)) {
        throw new \RuntimeException('PhpursCancelToken::toAmp() requires amphp/amp');
      }
      if ($this->ampDeferred === null) {
        $this->ampDeferred = new \Amp\DeferredCancellation();
        if ($this->cancelled) {
          $ex = ($this->reason instanceof \Throwable) ? $this->reason : null;
          try { $this->ampDeferred->cancel($ex); } catch (\Throwable $_) {}
        }
      }
      return $this->ampDeferred->getCancellation();
    }
  }
}
if (!\function_exists('phpurs_aff')) {
  function phpurs_aff(callable $operation, ?callable $map = null, ?bool $wantsToken = null): \Closure {
    if ($wantsToken === null) {
      $ref = new \ReflectionFunction(\Closure::fromCallable($operation));
      $wantsToken = $ref->getNumberOfParameters() > 0 || $ref->isVariadic();
    }
    return static function ($onError, $onSuccess) use ($operation, $map, $wantsToken): \Closure {
      $token = $wantsToken ? new \PhpursCancelToken() : null;
      $settled = false;
      $run = static function () use ($operation, $map, $wantsToken, $token, &$settled, $onError, $onSuccess): void {
        if ($settled) { return; }
        try {
          $result = $wantsToken ? $operation($token) : $operation();
        } catch (\Throwable $error) {
          if (!$settled) { $settled = true; $onError($error); }
          return;
        }
        if (!$settled) {
          $settled = true;
          if ($map !== null) { $result = $map($result); }
          $onSuccess($result);
        }
      };
      if (\class_exists(\Revolt\EventLoop::class)) {
        \Revolt\EventLoop::queue($run);
      } elseif (\class_exists(\PhpursEventLoop::class, false)) {
        \PhpursEventLoop::queue($run);
      } else {
        $run();
      }
      return static function ($cancelError, $onCancelError, $onCancelSuccess) use ($token, &$settled): void {
        if (!$settled) {
          $settled = true;
          if ($token !== null) { $token->cancel($cancelError); }
        }
        $onCancelSuccess(null);
      };
    };
  }
}
if (!\function_exists('phpurs_aff_sync')) {
  function phpurs_aff_sync(callable $operation, ?callable $map = null): \Closure {
    return static function ($onError, $onSuccess) use ($operation, $map): \Closure {
      $noop = static function ($cancelError, $onCancelError, $onCancelSuccess): void {
        $onCancelSuccess(null);
      };
      try {
        $result = $operation();
      } catch (\Throwable $error) {
        $onError($error);
        return $noop;
      }
      if ($map !== null) { $result = $map($result); }
      $onSuccess($result);
      return $noop;
    };
  }
}
if (!\function_exists('phpurs_aff_callback')) {
  function phpurs_aff_callback(callable $start, ?callable $map = null): \Closure {
    return static function ($onError, $onSuccess) use ($start, $map): \Closure {
      $settled = false;
      $canceler = null;
      $resolve = static function ($value) use (&$settled, $map, $onSuccess): void {
        if ($settled) { return; }
        $settled = true;
        if ($map !== null) { $value = $map($value); }
        $onSuccess($value);
      };
      $reject = static function ($error) use (&$settled, $onError): void {
        if ($settled) { return; }
        $settled = true;
        $onError($error);
      };
      try {
        $canceler = $start($resolve, $reject);
      } catch (\Throwable $error) {
        $reject($error);
      }
      return static function ($cancelError, $onCancelError, $onCancelSuccess) use (&$settled, &$canceler): void {
        if ($settled) {
          $onCancelSuccess(null);
          return;
        }
        $settled = true;
        $cleanup = $canceler;
        $canceler = null;
        if (\is_callable($cleanup)) {
          try {
            $cleanup($cancelError);
          } catch (\Throwable $error) {
            $onCancelError($error);
            return;
          }
        }
        $onCancelSuccess(null);
      };
    };
  }
}
if (!\function_exists('phpurs_aff_map')) {
  function phpurs_aff_map($aff, callable $map) {
    if (\is_object($aff) && \method_exists($aff, 'then')) {
      return \phpurs_promise_map($aff, $map);
    }
    return static function ($onError, $onSuccess) use ($aff, $map) {
      return $aff($onError, static function ($value) use ($onSuccess, $map) {
        return $onSuccess($map($value));
      });
    };
  }
}
if (!\function_exists('phpurs_effect')) {
  function phpurs_effect(callable $fn): \Closure {
    return static function () use ($fn) {
      return $fn();
    };
  }
}
if (!\function_exists('phpurs_spawn')) {
  function phpurs_spawn(callable $fn): void {
    if (\class_exists(\Revolt\EventLoop::class)) {
      \Revolt\EventLoop::queue(static function () use ($fn): void { $fn(); });
    } elseif (\class_exists(\PhpursEventLoop::class, false)) {
      \PhpursEventLoop::queue(static function () use ($fn): void { $fn(); });
    } else {
      $fn();
    }
  }
}
if (!\function_exists('phpurs_just')) {
  function phpurs_just($value) {
    if (\class_exists(\Data\Maybe\Data_Maybe_Just::class, false)) {
      return new \Data\Maybe\Data_Maybe_Just($value);
    }
    return (object) ['tag' => 'Just', 'value0' => $value];
  }
  function phpurs_nothing() {
    if (\class_exists(\Data\Maybe\Data_Maybe_Nothing::class, false)) {
      return \Data\Maybe\Data_Maybe_Nothing::$instance;
    }
    return (object) ['tag' => 'Nothing'];
  }
  function phpurs_from_nullable($value) {
    return $value === null ? \phpurs_nothing() : \phpurs_just($value);
  }
  function phpurs_to_nullable($maybe) {
    if ($maybe === null) { return null; }
    return \phpurs_variant_tag($maybe) === 'Just' ? \phpurs_variant_value($maybe, 0) : null;
  }
  function phpurs_left($error) {
    if (\class_exists(\Data\Either\Data_Either_Left::class, false)) {
      return new \Data\Either\Data_Either_Left($error);
    }
    return (object) ['tag' => 'Left', 'value0' => $error];
  }
  function phpurs_right($value) {
    if (\class_exists(\Data\Either\Data_Either_Right::class, false)) {
      return new \Data\Either\Data_Either_Right($value);
    }
    return (object) ['tag' => 'Right', 'value0' => $value];
  }
}
}

namespace Demo {
// ALL IMPORTS: 
// TO REQUIRE: 



$GLOBALS['Prim_undefined'] = function() { throw new \Exception("undefined"); };




// Demo_main
function majDemo_main(): int|\Closure {
  $__num = \func_num_args();
  if ($__num < 0) {
    $__fn = majDemo_main(...);
    return \phpurs_curry_fallback($__fn, \func_get_args(), 0);
  }
  return ($GLOBALS['Demo_add'])(1, 2);
}
$GLOBALS['Demo_main'] = majDemo_main(...);

}
