# phpurs Blitz Fix Report

- **Worktree:** `/Users/0x1/Documents/htdocs/blitz-24h/fix-phpurs`
- **Branch:** `blitz-fix/phpurs` (based on `v1.4.1` / `3077ad6`)
- **Scope:** All P0 and P1 compiler bugs in `phpurs` (effect-direct / `STArray.peek` inlining, `Ord String` / `Data.Map String` numeric-string coercion, `compare (-Inf) NaN` crash, Int32 wraparound, division-by-zero, Euclidean `div`/`mod`, IEEE-754 `\fdiv`, `-0.0` literal printing, Unicode `trim`, `EntryPoint` `setExitCode`), optimizer Int32 parity (`ScalarInduction`, `ArrayCallbacks`, `lowerIntAdd`), plus verified apply-ready unified diffs under `patches/*.patch` for sibling `phpurs-*` FFI repos.

---

## 1. Compiler Bugs Fixed (Committed on `blitz-fix/phpurs`)

### 1.1 [P0] `--release` Effect-Direct (`__ed_`) and `STArray.peek` Inlining Miscompilation
- **Commit:** `9d89d95` (`fix(phppass): track outer-scope liveness in StArrayHoist.Fold`)
- **Affected rewrites:** `purs-cmark --release` (Section 1) and `purs-deflate --release` (Bug 2)
- **Before (empirical repro):**
  - `purs-cmark --release`: crashed with PHP warnings (`Attempt to read property "lastChild" on null` / `"open" on null`) and failed CommonMark parity.
  - `purs-deflate --release`: 35/215 tests failed because `isFinal = true` was silently dropped to `null` (`[0, 0, 0, 255, 255]` instead of `[1, 0, 0, 255, 255]`).
- **Root cause:** `src/Phpurs/PhpPass/StArrayHoist/Fold.purs` ran `forwardTemps` independently on nested statement blocks (`PhpIf`, `PhpWhile`, `PhpSwitch`, `PhpTryCatch`) with zero outer-scope liveness information, while `isTempName` treated every `__ed_*` variable as an eligible dead-store temp. Whenever `EffectDirect` inlined a function containing a branch join (`$__ed_0___t2 = $__ed_0___st_v_1; goto __ed_0_end_branch_0;` in `purs-cmark`, or `$__ed_0___t0 = 1; goto __ed_0_end_branch_0;` in `purs-deflate`), `StArrayHoist.Fold` saw no subsequent read inside the inner `if` body and deleted the assignment.
- **Fix:** Thread a top-down `OuterScope` (`vars :: Set String`, `raws :: Boolean`) and loop-carried `beforeScope` through `foldStmts` and `forwardTemps`, keeping assignments live whenever a variable is referenced in enclosing scopes, loop headers, or unanalyzed `PhpRaw` statements.
- **Generated PHP verification (`purs-deflate --release`, `Codec.Deflate.Deflate/index.php`):**
  ```php
  $__ed_0___t0 = null;
  if (true) {
    $__ed_0___t0 = 1;
    goto __ed_0_end_branch_0;;
  }
  ```
- **After:** `purs-cmark --release` passes `PARITY spec=652/652 gfm=69/69 extra=19/19 hash=260f532-cbc299` (zero warnings); `purs-deflate --release` passes `PASS=215 FAIL=0 DIGEST=5a02fc5c`.
- **Regression tests:** `tests/codegen/phppass/effect-direct.mjs` (multi-type `Int`, `Number`, `String`, `Boolean`, `Record`, ADT, `newtype`, and `STArray.peek` branch-join liveness tests).

---

### 1.2 [P0] PHP Numeric-String Coercion in `Ord String` and `Data.Map String` (`RC-P1`, `RC-P8`, `purs-toml` Section 1.2)
- **Commit:** `ac6f6f4` (`fix(ord): lower String ordering to strcmp and add OrdStr specialization`)
- **Affected findings & rewrites:** `output-mismatch-5847b4ce`, `output-mismatch-0be19cea`, `output-mismatch-d253d97d`, `purs-toml` (`valid/key/numeric-08.toml`)
- **Before (empirical repro):**
  - PHP `<` / `>` coerces numeric strings (`"01" == "1"`, `"1e2" == "100"`, `"0" == "0e123"`), breaking antisymmetry of `Ord String` (`compare "01" "1" == GT` AND `compare "1" "01" == GT`) and corrupting `Data.Map String` lookup/insertion/splitting.
- **Root cause:**
  1. `src/Phpurs/CodeGen/Operators.purs` lowered `OpStringOrd` (`OpLt`, `OpLte`, `OpGt`, `OpGte`) to PHP `<`, `<=`, `>`, `>=`.
  2. `src/Phpurs/CodeGen/Intrinsics/Common.purs` lowered `ordStringImpl` via `$x < $y ? $lt : ($x === $y ? $eq : $gt)`.
  3. `src/Phpurs/PhpPass/OrdSpec` dispatched `$GLOBALS['__phpurs_ord_str_cmp']` into `OrdPrim` (which emitted PHP `<` / `>`) and `OrdPair`.
- **Fix:**
  - Lower `OpStringOrd` inequalities to `\strcmp($a, $b) < 0` (and `<=`, `>`, `>=` against `0`), keeping strict `===` / `!==` for equality.
  - Lower `ordStringImpl` via a single `$__oc_N = \strcmp($x, $y)` ternary.
  - Exclude `__phpurs_ord_str_cmp` from `OrdPrim` and `OrdPair` in `OrdSpec`, and add a dedicated `OrdStr` (`__phpurs_ord_str`) specialization using a single `\strcmp` call per comparison.
  - Add `\strcmp` (and `\fdiv`) to `safePurePhpBuiltins` in `src/Phpurs/PhpAst/Analysis.purs`.
- **Generated PHP verification (`purs-toml --release`):**
  ```php
  if (($comp_0 === ($GLOBALS['__phpurs_ord_str_cmp'] ?? false))) {
    return \Data\List\Internal\majData_majList_majInternal_insertmajAndmajLookupmajBy__phpurs_ord_str($k_1, $orig_2);
  }
  // Inside __phpurs_ord_str:
  if (($_dollar_clause2_4 instanceof \Data\List\Types\Data_List_Types_Cons && (\strcmp($_dollar_clause0_2, ($_dollar_clause2_4)->{'value0'}) > 0))) { ... }
  ```
- **After:** `output-mismatch-5847b4ce`, `output-mismatch-0be19cea`, `output-mismatch-d253d97d` all PASS; `purs-toml` passes `valid/key/numeric-08.toml` and 925/925 toml-test cases.
- **Regression tests:** `tests/codegen/phppass/ord-spec.mjs` (lexicographical numeric-string matrix including `"01"` vs `"1"`, `"10"` vs `"2"`, `"0"` vs `"0e123"`, `"1e2"` vs `"100"`, `" 1"` vs `"1"`), and updated `tests/codegen/tast/generic-deforest.mjs`.

---

### 1.3 [P0] `compare (-Inf) NaN` `--release` `FATAL: Failed pattern match` Crash (`RC-P2`)
- **Commit:** `a011bba` (`fix(tast): preserve IEEE-754 NaN GT fallback in OrdDeforest and Simplify`)
- **Affected findings:** `runtime-crash-a2e89266`
- **Before (empirical repro):**
  - `case compare (-Inf) NaN of LT -> ...; EQ -> ...; GT -> ...` crashed under `--release` with `FATAL: Failed pattern match`.
- **Root cause:** PureScript's `ordNumberImpl` returns `GT` in its fallback arm whenever `!(a < b)` and `!(a === b)`, which includes any comparison involving `NaN`. `src/Phpurs/TastPass/Simplify/OrdDeforest.purs` and `src/Phpurs/TastPass/Simplify.purs` deforested `isTag GT (compare a b)` on `Number` to `a > b`. When either operand is `NaN`, `a < b`, `a === b`, and `a > b` are all `false`, so all three branches failed and fell into `Fail "Failed pattern match"`.
- **Fix:** For non-total `ordNumberImpl`, lower `OrdGT` to `OpBooleanNot (OpNumberOrd OpLte a b)` (`!(a <= b)`) in single-level deforestation, 2-level lexicographical deforestation, and standalone `OpIsTag` deforestation (`tryDeforestOrdTag`). On `NaN`, `!(a <= b)` evaluates to `true`, matching `ordNumberImpl` identically across all 49 pairs of `{-Inf, -1.0, -0.0, 0.0, 1.0, +Inf, NaN}`.
- **After:** `runtime-crash-a2e89266` PASSES in both `--release` and `--dev`.
- **Regression tests:** `tests/codegen/tast/simplify-ord.mjs` (exhaustive 49-pair IEEE-754 comparison matrix).

---

### 1.4 [P0] 32-Bit `Int` Wraparound, Division-by-Zero, Euclidean `div`/`mod`, IEEE-754 `\fdiv`, and [P1] `-0.0` Literal Printer (`RC-P3..RC-P7`, `RC-P12`)
- **Commit:** `b48b578` (`fix(codegen): enforce Int32 wraparound, Euclidean div/mod, IEEE-754 fdiv, and -0.0 literal`)
- **Affected findings & rewrites:** `runtime-crash-6fbecb12`, `runtime-crash-bdb3350d`, `runtime-crash-e10f951e`, `runtime-crash-e8e88d66`, `output-mismatch-389d43d6`, `output-mismatch-788dc447`, `output-mismatch-8f825915`, `output-mismatch-a9ff36ae`, `output-mismatch-e460b52f`, `output-mismatch-e7b2f8a5`, `purs-toml` Section 1.4, `purs-symfony-yaml` Sections 1.3 and 1.5
- **Root causes & fixes:**
  1. **32-bit signed `Int` arithmetic (`RC-P3`, `RC-P7`):** `OpIntNegate`, `OpIntNum OpAdd`, and `OpIntNum OpSubtract` in `src/Phpurs/CodeGen/Operators.purs` previously emitted raw PHP `-`, `+`, `-`, promoting to 64-bit PHP `int` (or `float` on 64-bit overflow, tripping `: int` `TypeError`). They now wrap via `(($x << 32) >> 32)` whenever `intAbsBound` cannot statically prove the result stays in signed 32-bit range. `ArrayLoops/Fold.purs` also wraps `OpIntAddKind` `\array_sum` to signed 32-bit.
  2. **Euclidean `div` / `mod` and division-by-zero (`RC-P4`, `RC-P5`):** PHP `\intdiv` and `%` throw `DivisionByZeroError` on `0` and use truncating division on negative dividends. Added `\phpurs_int_div` and `\phpurs_int_mod` runtime helpers in `src/Phpurs/Printer/Runtime.purs`, `src/Phpurs/RuntimeNames.purs`, `src/Phpurs/Printer/File.purs`, and `src/Phpurs/PhpAst/Analysis.purs`:
     - Both return `0` when divisor is `0`, normalize inputs/results to signed 32-bit, and implement true Euclidean division (`0 <= mod x y < |y|` and `x = div x y * y + mod x y`).
     - `OpIntNum OpMod` fast-paths positive power-of-2 constants to `($a & (k - 1))` and other positive constants to `((($a % k) + k) % k)`, delegating dynamic/non-positive divisors to `\phpurs_int_mod`.
  3. **IEEE-754 float division (`RC-P6`):** `OpNumberNum OpDivide` now emits PHP 8's built-in `\fdiv($a, $b)` instead of `$a / $b`, returning `INF`/`-INF`/`NAN` on division by `0.0`/`-0.0` without throwing `DivisionByZeroError` (which previously also corrupted `Effect.Exception.try`).
  4. **`-0.0` literal printer and `ArrayLoops` fold guard (`RC-P12`):** `src/Phpurs/Printer/Expr.purs` (`printNumber`) checks `n == 0.0 && 1.0 / n < 0.0` and emits `"-0.0"` instead of `"0.0"`. `src/Phpurs/CodeGen/Loops/ArrayLoops/Fold.purs` restricts the `OpNumAddKind` `\array_sum` shortcut to strictly positive `+0.0` (`z == 0.0 && not (1.0 / z < 0.0)`) so `foldl (+) (-0.0) [-0.0]` preserves `-0.0`.
- **Generated PHP verification (`runtime-crash-bdb3350d`):**
  ```php
  if (($x_0 === 0.0)) {
    if ((\fdiv(1.0, $x_0) < 0.0)) {
      return "-0.0";
    }
    return "+0.0";
  }
  ```
- **Regression tests:** `tests/codegen/codegen/intrinsics-and-printer.mjs`, `tests/codegen/ffi/runtime-preamble.mjs`, and golden expectations in `tests/golden/expected/*`.

---

### 1.5 [P1] Unicode `String.Common.trim`, `EntryPoint` `setExitCode`, and Deferring `showStringImpl`/`showCharImpl`/`Data.Number.pow` to FFI (`RC-P13..RC-P16`)
- **Commits:** `288dd12` (`fix(codegen): fix trim Unicode whitespace, EntryPoint setExitCode, and defer show/pow to FFI`) + `9605acf`
- **Root causes & fixes:**
  1. `src/Phpurs/CodeGen/Intrinsics/Strings.purs`: `Data.String.Common.trim` previously lowered to PHP `\trim` (ASCII-only, missing `\x0b`, `\x0c`, U+00A0, U+FEFF, U+2000..U+200A, U+2028/2029, U+3000, etc.). Replaced with a byte-level PCRE2 regex matching all 25 ECMAScript `WhiteSpace` + `LineTerminator` code points (verified 0 mismatches across all 65,536 BMP code points against Node.js while preserving NUL bytes and WTF-8 lone surrogates). Hardened with possessive quantifiers (`++`) to prevent PCRE2 JIT stack exhaustion (`PREG_JIT_STACKLIMIT_ERROR`, which made `\preg_replace` return `null` on runs of >=7,000 whitespace characters), `(*SKIP)(*FAIL)` so interior whitespace runs scan in linear O(n) time instead of O(n^2) (verified at <1 ms on 1M-space and 1.2 MB mixed-Unicode interior runs with both `pcre.jit=1` and `pcre.jit=0`), and `/D` (`PCRE_DOLLAR_ENDONLY`).
  2. `src/Phpurs/CodeGen/Intrinsics/Primitives.purs`: Removed broken inline lowerings of `showStringImpl` (`\json_encode`), `showCharImpl` (`"'" . $c . "'"`), and `Data.Number.pow` (`\pow`, which emits PHP 8.5 deprecation notices on `pow(-0.0, -1.0)` and mismatches `Math.pow` on `NaN`/`±Inf`), delegating cleanly to FFI.
  3. `src/Phpurs/Printer/EntryPoint.purs`: After running `main()` and draining the event loop, check `\Node\Process\getExitCodeImpl()` (when defined) and call `exit($__phpursExit)` so `Node.Process.setExitCode` controls the process exit status. In `printExceptionHandler`, set `$GLOBALS['__phpurs_fatal_exit'] = true;` before `exit(1);` so `Node\Process`'s shutdown handler never overwrites an abnormal exit status `1` with a pending `setExitCode 0` or `setExitCode 7` on uncaught exceptions.
- **Regression tests:** `tests/codegen/codegen/string-intrinsics.mjs` (including 20k/100k ASCII and Unicode whitespace runs with `pcre.jit=1` and `pcre.jit=0`), `tests/codegen/ffi/runtime-preamble.mjs` (including `setExitCode 0`/`7` + uncaught exception, caught exception, explicit `exitImpl`, and `abort`), and golden expectations.

---

### 1.6 Optimizer & Callback Parity with Int32 Wraparound and Patched FFI Contracts
- **Commits:** `0f94e85` (`fix(opt): preserve Int32 wraparound and Euclidean mod in ScalarInduction and callbacks`) + `9605acf`
- **Changes:**
  - `src/Phpurs/PhpPass/ScalarInduction/{Analyze,Emit}.purs`: Recognize 32-bit wrapped induction steps (`(($i +/- 1) << 32) >> 32`), wrapped accumulators, Euclidean `((($i % m) + m) % m)`, and power-of-2 bitmasks `($i & (m - 1))` (with `mask < top` guard), with signed 32-bit range guards on `iv`, `bound`, `ivFinal`, and filtered initial accumulators plus final `($res << 32) >> 32` wrap on wrapped rules.
  - **Compile-time Int32 overflow fix in `ScalarInduction/Analyze.purs`:** `simplifyAdd` and `simplifySub` previously constant-folded `(PhpInt x, PhpInt y)` with PureScript's 32-bit wrapping `+`/`-`. On wrapped Int32 loops with unreachable boundary exits (`i > 2147483647` step +1, or `i < -2147483648` step -1), `ivFinal` wrapped at compile time to `-2147483648` / `2147483647`, bypassing `inInt32Range` and miscompiling diverging loops into immediate bogus returns (`3` / `4`). Both helpers now fold `PhpInt` literals only when `Int.fromNumber (Int.toNumber x +/- Int.toNumber y)` fits in signed 32-bit range `[-2147483648, 2147483647]`; otherwise they emit `PhpBinOp "+"` / `"-"` (`$__si_ivf_0 = (2147483647 + 1)` / `(-2147483648 - 1)`) so PHP evaluates the exact 64-bit value (`2147483648` / `-2147483649`) and `inInt32Range` rejects the closed form.
  - `src/Phpurs/CodeGen/Intrinsics/Common.purs` (`lowerIntAdd`) and `src/Phpurs/TastPass/ArrayCallbacks.purs`: Guard the inline `Data.Semiring.intAdd` fast path to signed 32-bit results (`\is_int($res) && $res >= -2147483648 && $res <= 2147483647`), delegating out-of-range results to `Data\Semiring\intAdd`. This keeps the 99.9999% hot path shift-free and preserves exact semantic parity with both unpatched and patched `phpurs-prelude`.
  - `src/Phpurs/Foreign/NativeCallbacks.purs` and `src/Phpurs/Foreign/Traversals.purs`: Add the SHA-256 hashes of the patched `Semiring.php` and `Array.php` alongside the existing v1.4.1 hashes so specialization stays active both before and after sibling patches are applied.
  - Added `ScalarInduction Int32 wrapped arithmetic` and `ScalarInduction Int32 compile-time overflow` regression tests in `tests/codegen/phppass/scalar-induction.mjs` and updated codegen tests (`generic-deforest.mjs`, `tco-direct.mjs`, `unary-operators.mjs`, `thunk-fusion.mjs`, `callback-specialization.mjs`, `array-callbacks.mjs`, `intrinsics-and-printer.mjs`).

---

## 2. Sibling FFI Package Patches (`patches/*.patch`)

- **Commits:** `8e45b5a` (`chore(patches): add verified sibling phpurs-* FFI patches`) + `9605acf`
- All 6 patches were developed and verified empirically in `/tmp` against fresh copies of `/Users/0x1/Documents/htdocs/phpurs/phpurs-*` (never editing any sibling repo in-place). Every patch passes `git apply --check`, `git apply`, and `php -l`.

| Patch File | Target Repo | Fixes Covered |
| --- | --- | --- |
| `patches/phpurs-prelude.patch` | `phpurs-prelude` | `Data/Ord.php` (`ordStringImpl` via `\strcmp`, `RC-P1`/`RC-P8`); `Data/Semiring.php` (`$intAdd` 32-bit wrap, `RC-P3`); `Data/Show.php` (PureScript `showStringImpl` with UTF-8 + lone-surrogate U+FFFD normalization, `RC-P15`; shortest-dtoa ECMA-262 `showNumberImpl` independent of PHP `precision=14`, `RC-P16` / `purs-toml` Section 1.3; exact `showCharImpl` escaping branching on `\strlen($c) === 1` without `\mb_ord` and normalizing 3-byte WTF-8 lone surrogates `0xED 0xA0..0xBF 0x80..0xBF` to `U+FFFD`, verified 0 mismatches across all 65,536 BMP code points vs Node.js, `output-mismatch-5ba6573d`) |
| `patches/phpurs-integers.patch` | `phpurs-integers` | `Data/Int.php`: `fromNumberImpl` signed 32-bit bounds `[-2147483648, 2147483647]` (`RC-P10` / `purs-symfony-yaml` Section 1.2); `quot`/`rem` zero-divisor `0` + Int32 wrap (`RC-P4`/`RC-P5`); `pow` exact `Math.pow(x, y) | 0` without PHP 8.5 deprecation (`RC-P9`) |
| `patches/phpurs-arrays.patch` | `phpurs-arrays` | `Data/Array.php`: `sliceImpl` clamping negative `$s`/`$e` indices against `count($l)` (`RC-P11`) |
| `patches/phpurs-numbers.patch` | `phpurs-numbers` | `Data/Number.php`: `pow` matching ECMAScript `Math.pow` on `-0.0`, `NaN`, and `±Inf` without PHP 8.5 deprecation notice (`RC-P13`) |
| `patches/phpurs-strings.patch` | `phpurs-strings` | `Data/String/Common.php`: `$trim` matching all 25 ECMAScript `WhiteSpace` + `LineTerminator` code points with possessive quantifiers (`++`), linear-time `(*SKIP)(*FAIL)`, and `/D` (`RC-P14`) |
| `patches/phpurs-node-process.patch` | `phpurs-node-process` | `Node/Process.php`: guarded `register_shutdown_function` exit-code handler for `setExitCodeImpl` that respects `$GLOBALS['__phpurs_fatal_exit']`, `explicitExitState()` (including `abortImpl`, `exitProcess`, `exitImpl`), and `\error_get_last()` |

---

## 3. End-to-End Verification Matrix

All builds and tests used the worktree's own compiled bundle built into `/tmp/phpurs-after.js` (`--no-cache`) with `CARGO_BUILD_JOBS=2 GOMAXPROCS=2 RAYON_NUM_THREADS=2`.

| Suite / Target | Result | Details |
| --- | --- | --- |
| `spago build` | PASS | 0 warnings, 0 errors |
| `purs-tidy check` + `prettier --check` | PASS | All `.purs`, `.js`, `.mjs`, `.json`, `.yaml`, `.yml` clean |
| `tools/check/check-conventions.mjs` | PASS | 290 modules checked: 0 errors, 0 warnings |
| `tools/docs/docs-source-map.mjs --check` | PASS | 290 modules across 10 layers up to date |
| `tools/check/check-docs.mjs --strict` + `sync-docs.mjs --check` | PASS | 59 docs checked: 0 errors, 0 warnings; 9 files synchronized |
| `tools/check/check-shell.sh` | PASS | 9 shell scripts checked |
| `tests/golden/run.mjs` | PASS | 13 files across 12 cases match |
| Full `test:codegen` suite (unpatched FFI, all 6 dirs) | PASS | **347 passed, 0 failed**, 4 platform-skipped |
| Full `test:codegen` suite (patched FFI, all 6 dirs) | PASS | **347 passed, 0 failed**, 4 platform-skipped |
| Adversarial repro 1: `ScalarInduction` `i > 2147483647` / `i < -2147483648` | PASS | Emits `(2147483647 + 1)` / `(-2147483648 - 1)`, rejects closed form, diverges matching `purs` JS; terminating boundary loops match JS `[2,2,3,3,3]` |
| Adversarial repro 2: `Data.String.Common.trim` >=10k-1M whitespace runs | PASS | Direct + higher-order `map SC.trim` match JS `[10002,1,10002,1]`; 65,536/65,536 BMP exact parity; <1 ms on 1M-space and 1.2 MB mixed-Unicode interior runs (`pcre.jit=1` and `pcre.jit=0`) |
| Adversarial repro 3: `showCharImpl` lone surrogates (`0xD800`..`0xDFFF`) | PASS | Byte-for-byte identical stdout hex (`27efbfbd27`) vs Node.js; 0 mismatches across all 65,536 BMP code points |
| Adversarial repro 4: `Node.Process.setExitCode 0`/`7` + uncaught exception / `abort` / `exit'` / caught exception | PASS | Uncaught exception exits `1` after `setExitCode 0` or `7`; normal return exits `7`; `exit' 3` exits `3`; `abort` exits `1`; caught exception exits `7` |
| `purs-diff-fuzz/findings/phpurs/*` (`--release`, with `patches/*`) | PASS | **22/22 PASS** (2 non-`phpurs` exclusions documented below) |
| `purs-cmark --release` | PASS | `PARITY spec=652/652 gfm=69/69 extra=19/19 hash=260f532-cbc299` |
| `purs-deflate --release` | PASS | `PASS=215 FAIL=0 DIGEST=5a02fc5c` |
| `purs-toml --release` (patched FFI, default PHP `precision=14`) | PASS | `94 / 94` unit + `925 / 925` toml-test (`output_sha256_prefix=b339e2bb843d9513`, byte-for-byte identical to official `purs` JS) |
| `purs-symfony-yaml --release` (patched FFI, default PHP `precision=14`) | PASS | `534 / 534` unit + `124 / 124` oracle differential suite |

---

## 4. Remaining Out-of-Scope Items

Two fixtures under `purs-diff-fuzz/findings/phpurs/` are outside the `phpurs` compiler repository and remain intentionally untouched:
1. `compile-error-5d378943` (`RC-S3` in `FINDINGS_REPORT.md`): Typechecker failure (`NoInstanceFound` for `Data.Show.Show ?t7`) inside the shared `mu` frontend, tracked by the `fix-mu` track.
2. `output-mismatch-54fed7e2` (`RC-B1` in `FINDINGS_REPORT.md`, P3): Spec boundary difference in `Data.String.Regex.replace` where JavaScript interprets `$&` in replacement strings whereas PHP `preg_replace` treats `$&` literally (requires JS replacement-string parser in `phpurs-strings` if JS-quirk parity is desired).

---

## 5. Exact Merge Notes

1. **Merge `blitz-fix/phpurs` into `phpurs`:**
   ```bash
   cd /Users/0x1/Documents/htdocs/phpurs/phpurs
   git merge --no-ff blitz-fix/phpurs
   npm run build
   npm run check
   ```
   If distributing prebuilt native binaries (`bin/phpurs-native`, etc.), rebuild them via `npm run build:native` / `npm run build:native-go` after merging.
2. **Apply sibling FFI patches** (order-independent; `phpurs` accepts both pre-patch and post-patch FFI hashes):
   ```bash
   for p in /Users/0x1/Documents/htdocs/blitz-24h/fix-phpurs/patches/*.patch; do
     pkg="$(basename "$p" .patch)"
     (cd "/Users/0x1/Documents/htdocs/phpurs/$pkg" && git apply --check "$p" && git apply "$p")
   done
   ```
3. **Post-merge verification in rewrite repos:**
   - Remove the temporary `--dev` workaround for `phpurs` in `purs-cmark/test-backends.sh` and `-d precision=-1` workaround in `purs-toml`/`purs-symfony-yaml` once both `phpurs` and `patches/phpurs-*.patch` are merged.
