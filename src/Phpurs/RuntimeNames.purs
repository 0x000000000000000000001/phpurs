-- | Canonical names of the generated PHP runtime helpers.
module Phpurs.RuntimeNames
  ( adaptFn
  , aff
  , affCallback
  , affMap
  , affSync
  , cancelTokenClass
  , curryFallback
  , dataClassPrefix
  , effect
  , effectMap
  , executeEffect
  , exportAttrClass
  , ffiBodyMarker
  , ffiPreambleMarker
  , fromNullable
  , intDiv
  , intMod
  , internalCallableInterface
  , just
  , left
  , maybeJustClass
  , maybeNothingClass
  , nothing
  , orderingEqClass
  , orderingGtClass
  , orderingLtClass
  , phpursAbiVersion
  , phpursAffFromOperation
  , phpursApply
  , phpursNonCancellable
  , phpursRecordGet
  , phpursRoot
  , phpursVariantTag
  , phpursVariantValue
  , promise
  , promiseMap
  , qualified
  , record
  , refNew
  , refRead
  , refWrite
  , right
  , spawn
  , thenableClass
  , toNullable
  , value
  ) where

import Prelude

-- | Generated-output root, resolved once from the runtime file.
phpursRoot :: String
phpursRoot = "phpurs_root"

phpursAffFromOperation :: String
phpursAffFromOperation = "phpurs_aff_from_operation"

phpursNonCancellable :: String
phpursNonCancellable = "phpurs_non_cancellable"

phpursApply :: String
phpursApply = "phpurs_apply"

phpursAbiVersion :: String
phpursAbiVersion = "phpurs_abi_version"

phpursVariantTag :: String
phpursVariantTag = "phpurs_variant_tag"

phpursVariantValue :: String
phpursVariantValue = "phpurs_variant_value"

phpursRecordGet :: String
phpursRecordGet = "phpurs_record_get"

curryFallback :: String
curryFallback = "phpurs_curry_fallback"

executeEffect :: String
executeEffect = "phpurs_execute_effect"

intDiv :: String
intDiv = "phpurs_int_div"

intMod :: String
intMod = "phpurs_int_mod"

-- | Structural JSON-like conversion: associative arrays become stdClass,
-- | lists stay lists. The root follows the value itself.
value :: String
value = "phpurs_value"

-- | Like `value`, but the root is always a record.
record :: String
record = "phpurs_record"

-- | Build the thenable shape expected by the Promise/Aff runtime.
promise :: String
promise = "phpurs_promise"

-- | Map the resolved value of a thenable.
promiseMap :: String
promiseMap = "phpurs_promise_map"

-- | Map the value produced by an Effect thunk.
effectMap :: String
effectMap = "phpurs_effect_map"

-- | Adapt a foreign-returned PHP Closure to phpurs's dual curried/multi-arg ABI.
adaptFn :: String
adaptFn = "phpurs_adapt_fn"

-- | Cooperative cancellation token shared by EffectFnAff helpers and idiomatic FFI.
cancelTokenClass :: String
cancelTokenClass = "PhpursCancelToken"

-- | Run a throwing/suspending PHP callable on a Revolt Fiber as an EffectFnAff.
aff :: String
aff = "phpurs_aff"

-- | Run a throwing synchronous PHP callable as an EffectFnAff without queueing a Fiber.
affSync :: String
affSync = "phpurs_aff_sync"

-- | Attribute class for exporting PHP declarations under reserved PureScript names.
exportAttrClass :: String
exportAttrClass = "PhpursExport"

-- | Replayable Promise/Aff thenable wrapper class emitted by `runtime.php`.
thenableClass :: String
thenableClass = "PhpursThenable"

-- | Marker interface implemented by internal non-ADT callable wrappers.
internalCallableInterface :: String
internalCallableInterface = "Phpurs_InternalCallable"

-- | Shared prefix for fallback generic variant classes (`Phpurs_Data0`..`Phpurs_Data12`).
dataClassPrefix :: String
dataClassPrefix = "Phpurs_Data"

-- | Build a one-winner, cancellable EffectFnAff from a callback starter `($resolve, $reject) -> ?canceler`.
affCallback :: String
affCallback = "phpurs_aff_callback"

-- | Map the resolved value of an EffectFnAff.
affMap :: String
affMap = "phpurs_aff_map"

-- | Wrap a PHP callable as a lazy Effect thunk.
effect :: String
effect = "phpurs_effect"

-- | Queue a background task on Revolt (or run immediately when Revolt is absent).
spawn :: String
spawn = "phpurs_spawn"

-- | Construct or convert Data.Maybe and Data.Either values from PHP FFI.
just :: String
just = "phpurs_just"

nothing :: String
nothing = "phpurs_nothing"

fromNullable :: String
fromNullable = "phpurs_from_nullable"

toNullable :: String
toNullable = "phpurs_to_nullable"

left :: String
left = "phpurs_left"

right :: String
right = "phpurs_right"

refNew :: String
refNew = "phpurs_ref_new"

refRead :: String
refRead = "phpurs_ref_read"

refWrite :: String
refWrite = "phpurs_ref_write"

-- | Internal delimiters separating an idiomatic FFI namespace preamble from
-- | module-scoped wrappers when passing foreign output to the printer.
ffiPreambleMarker :: String
ffiPreambleMarker = "/*__PHPURS_FFI_PREAMBLE__*/\n"

ffiBodyMarker :: String
ffiBodyMarker = "\n/*__PHPURS_FFI_BODY__*/\n"

-- | Fully qualify a helper call from inside a generated PHP namespace.
qualified :: String -> String
qualified name = "\\" <> name

-- | Canonical mangled PHP class names for core Prelude ADTs recognized by passes.
maybeJustClass :: String
maybeJustClass = "Data_Maybe_Just"

maybeNothingClass :: String
maybeNothingClass = "Data_Maybe_Nothing"

orderingLtClass :: String
orderingLtClass = "Data_Ordering_LT"

orderingEqClass :: String
orderingEqClass = "Data_Ordering_EQ"

orderingGtClass :: String
orderingGtClass = "Data_Ordering_GT"
