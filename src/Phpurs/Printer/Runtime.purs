-- | PHP runtime assembled once per output. Data classes remain namespace-local;
-- | curry/effect/reference/boundary/FFI helpers live in a shared global runtime
-- | file and are referenced through qualified `\phpurs_*` calls.
module Phpurs.Printer.Runtime (dataClasses, sharedRuntime, sharedRuntimeFile, bundleHeader) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Data.Tuple (Tuple(..))
import Phpurs.Printer.RuntimeBoundary
  ( adaptFnHelper
  , conversionHelpers
  , promiseHelpers
  , rootHelpers
  )
import Phpurs.Printer.RuntimeFfi (ffiHelpers)
import Phpurs.RuntimeNames as Names

nameSubstitutions :: Array (Tuple String String)
nameSubstitutions =
  [ Tuple "__ROOT__" Names.phpursRoot
  , Tuple "__ABI_VERSION__" Names.phpursAbiVersion
  , Tuple "__VARIANT_TAG__" Names.phpursVariantTag
  , Tuple "__VARIANT_VALUE__" Names.phpursVariantValue
  , Tuple "__RECORD_GET__" Names.phpursRecordGet
  , Tuple "__AFF_FROM_OP__" Names.phpursAffFromOperation
  , Tuple "__NON_CANCELLABLE__" Names.phpursNonCancellable
  , Tuple "__APPLY__" Names.phpursApply
  , Tuple "__CURRY__" Names.curryFallback
  , Tuple "__EXEC_EFFECT__" Names.executeEffect
  , Tuple "__INT_DIV__" Names.intDiv
  , Tuple "__INT_MOD__" Names.intMod
  , Tuple "__REF_NEW__" Names.refNew
  , Tuple "__REF_READ__" Names.refRead
  , Tuple "__REF_WRITE__" Names.refWrite
  , Tuple "__VALUE__" Names.value
  , Tuple "__RECORD__" Names.record
  , Tuple "__PROMISE_MAP__" Names.promiseMap
  , Tuple "__PROMISE__" Names.promise
  , Tuple "__EFFECT_MAP__" Names.effectMap
  , Tuple "__ADAPT_FN__" Names.adaptFn
  , Tuple "__THENABLE__" Names.thenableClass
  , Tuple "__EXPORT_ATTR__" Names.exportAttrClass
  , Tuple "__CANCEL_TOKEN__" Names.cancelTokenClass
  , Tuple "__AFF__" Names.aff
  , Tuple "__AFF_SYNC__" Names.affSync
  , Tuple "__AFF_CALLBACK__" Names.affCallback
  , Tuple "__AFF_MAP__" Names.affMap
  , Tuple "__FFI_EFFECT__" Names.effect
  , Tuple "__SPAWN__" Names.spawn
  , Tuple "__JUST__" Names.just
  , Tuple "__NOTHING__" Names.nothing
  , Tuple "__FROM_NULLABLE__" Names.fromNullable
  , Tuple "__TO_NULLABLE__" Names.toNullable
  , Tuple "__LEFT__" Names.left
  , Tuple "__RIGHT__" Names.right
  ]

replaceNames :: String -> String
replaceNames text = foldl
  (\acc (Tuple token target) -> String.replaceAll (Pattern token) (Replacement target) acc)
  text
  nameSubstitutions

sharedRuntime :: String
sharedRuntime = replaceNames
  ( rootHelpers
      <> curryFallback
      <> effectHelpers
      <> intHelpers
      <> referenceHelpers
      <> conversionHelpers
      <> adaptFnHelper
      <> promiseHelpers
      <> ffiHelpers
  )

sharedRuntimeFile :: String
sharedRuntimeFile = "<?php\n\n" <> sharedRuntime

-- | Runtime block prepended to a bundle before its module namespaces.
bundleHeader :: String
bundleHeader = "<?php\n\nnamespace {\n" <> sharedRuntime <> "}\n\n"

-- | The generic data representation supports constructor arities 0 through 12.
dataClasses :: String
dataClasses =
  "if (!class_exists(__NAMESPACE__ . '\\\\" <> Names.dataClassPrefix <> "0')) {\n"
    <> String.joinWith "" (map dataClass (Array.range 0 12))
    <> "}\n"
  where
  dataClass arity =
    let
      fields = map (\index -> "value" <> show index) (Array.take arity (Array.range 0 11))
      args = map ("$" <> _) fields
      properties = if Array.null fields then "" else " public " <> String.joinWith ", " args <> ";"
      assignments = String.joinWith ""
        (map (\field -> " $this->" <> field <> " = $" <> field <> ";") fields)
    in
      "  class " <> Names.dataClassPrefix <> show arity <> " { public $tag;" <> properties
        <> " public function __construct("
        <> String.joinWith ", " ([ "$t" ] <> args)
        <> ") { $this->tag = $t;"
        <> assignments
        <> " } }\n"

curryFallback :: String
curryFallback =
  """if (!\function_exists('__CURRY__')) {
  function __CURRY__($fn, $args, $expected) {
    $missing = $expected - \count($args);
"""
    <> String.joinWith ""
      ( map (\arity -> specializedCurry (Array.take arity [ "a", "b", "c", "d" ]))
          (Array.range 1 4)
      )
    <>
      """    return function(...$more) use ($fn, $args, $expected) {
      $merged = \array_merge($args, $more);
      if (\count($merged) >= $expected) {
        $res = $fn(...\array_slice($merged, 0, $expected));
        if (\count($merged) > $expected) {
          return $res(...\array_slice($merged, $expected));
        }
        return $res;
      }
      return __CURRY__($fn, $merged, $expected);
    };
  }
}
"""

-- | One to four missing arguments use fixed PHP parameters. Larger partial
-- | applications use the variadic fallback above. Both paths allow extra args.
specializedCurry :: Array String -> String
specializedCurry args =
  let
    arity = Array.length args
    n = show arity
    params = Array.mapWithIndex (\index arg -> "$" <> arg <> (if index == 0 then "" else " = null"))
      args
    appendArgs supplied = String.joinWith " " (map (\arg -> "$args[] = $" <> arg <> ";") supplied)
    partialCounts = if arity > 1 then Array.range 1 (arity - 1) else []
    partialCalls = map
      ( \count -> "        if ($num === " <> show count <> ") { "
          <> appendArgs (Array.take count args)
          <> " return __CURRY__($fn, $args, $expected); }\n"
      )
      partialCounts
  in
    "    if ($missing === " <> n <> ") {\n"
      <> "      return function("
      <> String.joinWith ", " params
      <> ") use ($fn, $args, $expected) {\n"
      <> "        $num = \\func_num_args();\n"
      <> String.joinWith "" partialCalls
      <> "        if ($num > "
      <> n
      <> ") {\n"
      <> "          $merged = \\array_merge($args, \\func_get_args());\n"
      <> "          $res = $fn(...\\array_slice($merged, 0, $expected));\n"
      <> "          return $res(...\\array_slice($merged, $expected));\n"
      <> "        }\n"
      <> "        "
      <> appendArgs args
      <> "\n"
      <> "        return $fn(...$args);\n"
      <> "      };\n"
      <> "    }\n"

effectHelpers :: String
effectHelpers =
  """if (!\function_exists('__EXEC_EFFECT__')) {
  function __EXEC_EFFECT__($val) {
    if (\is_callable($val)) {
      return $val($GLOBALS['Data_Unit_unit']);
    }
    return $val;
  }
}
"""

intHelpers :: String
intHelpers =
  """if (!\function_exists('__INT_DIV__')) {
  function __INT_DIV__($x, $y): int {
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
  function __INT_MOD__($x, $y): int {
    $x = ($x << 32) >> 32;
    $y = ($y << 32) >> 32;
    if ($y === 0) {
      return 0;
    }
    $yy = $y < 0 ? -$y : $y;
    return (($x % $yy) + $yy) % $yy;
  }
}
"""

referenceHelpers :: String
referenceHelpers =
  """if (!\function_exists('__REF_NEW__')) {
  function __REF_NEW__($value) {
    return (object)['value' => $value];
  }
  function __REF_READ__($ref) {
    return $ref->value;
  }
  function __REF_WRITE__($ref, $value) {
    $ref->value = $value;
    return null;
  }
}
"""
