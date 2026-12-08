-- | Idiomatic FFI runtime helpers: EffectFnAff runners, cooperative
-- | cancellation tokens, PHP 8 attributes, and Maybe/Either constructors.
module Phpurs.Printer.RuntimeFfi (ffiHelpers) where

import Prelude

-- | Combined idiomatic FFI helpers appended to the shared runtime.
ffiHelpers :: String
ffiHelpers = attributeClasses <> cancelTokenClass <> affHelpers <> adtHelpers

attributeClasses :: String
attributeClasses =
  """if (!\class_exists('PhpursExport')) {
  #[\Attribute(\Attribute::TARGET_ALL)]
  final class PhpursExport {
    public function __construct(public string $name) {}
  }
}
"""

cancelTokenClass :: String
cancelTokenClass = cancelTokenHeader <> cancelTokenAmpBridge <> "  }\n}\n"

cancelTokenHeader :: String
cancelTokenHeader =
  """if (!\class_exists('PhpursCancelToken')) {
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
"""

cancelTokenAmpBridge :: String
cancelTokenAmpBridge =
  """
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
"""

affHelpers :: String
affHelpers = affCoreHelpers <> affCallbackHelpers <> effectSpawnHelpers

affCoreHelpers :: String
affCoreHelpers =
  """if (!\function_exists('phpurs_aff')) {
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
"""

affCallbackHelpers :: String
affCallbackHelpers =
  """if (!\function_exists('phpurs_aff_callback')) {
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
"""

effectSpawnHelpers :: String
effectSpawnHelpers =
  """if (!\function_exists('phpurs_effect')) {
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
    } else {
      $fn();
    }
  }
}
"""

adtHelpers :: String
adtHelpers =
  """if (!\function_exists('phpurs_just')) {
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
"""
