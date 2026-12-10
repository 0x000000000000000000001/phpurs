-- | Idiomatic FFI runtime helper templates: EffectFnAff runners, cooperative
-- | cancellation tokens, PHP 8 attributes, and Maybe/Either constructors.
-- | Placeholders (`__...__`) are substituted once in `Phpurs.Printer.Runtime`.
module Phpurs.Printer.RuntimeFfi (ffiHelpers) where

import Prelude

-- | Combined idiomatic FFI helpers appended to the shared runtime.
ffiHelpers :: String
ffiHelpers = attributeClasses <> cancelTokenClass <> affHelpers <> adtHelpers

attributeClasses :: String
attributeClasses =
  """if (!\class_exists('__EXPORT_ATTR__')) {
  #[\Attribute(\Attribute::TARGET_ALL)]
  final class __EXPORT_ATTR__ {
    public function __construct(public string $name) {}
  }
}
"""

cancelTokenClass :: String
cancelTokenClass = cancelTokenHeader <> cancelTokenAmpBridge <> "  }\n}\n"

cancelTokenHeader :: String
cancelTokenHeader =
  """if (!\class_exists('__CANCEL_TOKEN__')) {
  final class __CANCEL_TOKEN__ {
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
        throw new \RuntimeException('__CANCEL_TOKEN__::toAmp() requires amphp/amp');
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
affHelpers = affHelper <> affSyncHelper <> affCallbackHelper <> affMapHelper <> effectSpawnHelpers

affHelper :: String
affHelper =
  """if (!\function_exists('__AFF__')) {
  function __AFF__(callable $operation, ?callable $map = null, ?bool $wantsToken = null): \Closure {
    if ($wantsToken === null) {
      $ref = new \ReflectionFunction(\Closure::fromCallable($operation));
      $wantsToken = $ref->getNumberOfParameters() > 0 || $ref->isVariadic();
    }
    return static function ($onError, $onSuccess) use ($operation, $map, $wantsToken): \Closure {
      $token = $wantsToken ? new \__CANCEL_TOKEN__() : null;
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
"""

affSyncHelper :: String
affSyncHelper =
  """if (!\function_exists('__AFF_SYNC__')) {
  function __AFF_SYNC__(callable $operation, ?callable $map = null): \Closure {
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

affCallbackHelper :: String
affCallbackHelper =
  """if (!\function_exists('__AFF_CALLBACK__')) {
  function __AFF_CALLBACK__(callable $start, ?callable $map = null): \Closure {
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
"""

affMapHelper :: String
affMapHelper =
  """if (!\function_exists('__AFF_MAP__')) {
  function __AFF_MAP__($aff, callable $map) {
    if (\is_object($aff) && \method_exists($aff, 'then')) {
      return \__PROMISE_MAP__($aff, $map);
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
  """if (!\function_exists('__FFI_EFFECT__')) {
  function __FFI_EFFECT__(callable $fn): \Closure {
    return static function () use ($fn) {
      return $fn();
    };
  }
}
if (!\function_exists('__SPAWN__')) {
  function __SPAWN__(callable $fn): void {
    if (\class_exists(\Revolt\EventLoop::class)) {
      \Revolt\EventLoop::queue(static function () use ($fn): void { $fn(); });
    } elseif (\class_exists(\PhpursEventLoop::class, false)) {
      \PhpursEventLoop::queue(static function () use ($fn): void { $fn(); });
    } else {
      $fn();
    }
  }
}
"""

adtHelpers :: String
adtHelpers =
  """if (!\function_exists('__JUST__')) {
  function __JUST__($value) {
    if (\class_exists(\Data\Maybe\Data_Maybe_Just::class, false)) {
      return new \Data\Maybe\Data_Maybe_Just($value);
    }
    return (object) ['tag' => 'Just', 'value0' => $value];
  }
  function __NOTHING__() {
    if (\class_exists(\Data\Maybe\Data_Maybe_Nothing::class, false)) {
      return \Data\Maybe\Data_Maybe_Nothing::$instance;
    }
    return (object) ['tag' => 'Nothing'];
  }
  function __FROM_NULLABLE__($value) {
    return $value === null ? \__NOTHING__() : \__JUST__($value);
  }
  function __TO_NULLABLE__($maybe) {
    if ($maybe === null) { return null; }
    return \__VARIANT_TAG__($maybe) === 'Just' ? \__VARIANT_VALUE__($maybe, 0) : null;
  }
  function __LEFT__($error) {
    if (\class_exists(\Data\Either\Data_Either_Left::class, false)) {
      return new \Data\Either\Data_Either_Left($error);
    }
    return (object) ['tag' => 'Left', 'value0' => $error];
  }
  function __RIGHT__($value) {
    if (\class_exists(\Data\Either\Data_Either_Right::class, false)) {
      return new \Data\Either\Data_Either_Right($value);
    }
    return (object) ['tag' => 'Right', 'value0' => $value];
  }
}
"""
