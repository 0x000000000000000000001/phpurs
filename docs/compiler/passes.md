# Pass contract cards

Every local pass is a pure module transformation: no I/O, no mutation of input
nodes, and an explicit fallback whenever a proof or safety valve refuses the
rewrite. Numeric safety valves live in [`src/Phpurs/Budget.purs`](../../src/Phpurs/Budget.purs);
the shared TAST pass protocol lives in
[`src/Phpurs/TastPass/Protocol.purs`](../../src/Phpurs/TastPass/Protocol.purs).

Passes are listed below in their exact execution order (see
[`src/Phpurs/CodeGen.purs`](../../src/Phpurs/CodeGen.purs) and
[`pipeline.md`](pipeline.md#exact-pass-order)). All direct tests live under
`tests/codegen/direct/`.

## Summary

### TAST optimization passes (`Phpurs.TastPass.*`)

| # | Pass | Responsibility | Direct test |
| ---: | --- | --- | --- |
| 1 | [`PartialBindings`](#partialbindings) | Reuse partial applications inside closed, immediately consumed chains | `partial-bindings.mjs` |
| 2 | [`ThunkFusion`](#thunkfusion) | Fuse immediately forced `Unit -> Int` chains into scalar TCO workers | `thunk-fusion.mjs` |
| 3 | [`StateFusion`](#statefusion) | Execute proven `State` chains in private scalar loops | `state-fusion.mjs` |
| 4 | [`CallbackSpecialization`](#callbackspecialization) | Specialize proven list folds for native binary `Int` callbacks | `callback-specialization.mjs` |
| 5 | [`ArrayCallbacks`](#arraycallbacks) | Specialize contracted FFI `Array` folds and filters | `array-callbacks.mjs` |
| 6 | [`EnumRegions`](#enumregions) | Prove closed local ADT regions and private scalar/nullable/array layouts | `enum-regions.mjs`, golden `adt` |
| 7 | [`GenericDeforest`](#genericdeforest) | Deforest `Data.Generic.Rep` `genericEq`, `genericCompare`, and `genericShow` | `generic-deforest.mjs` |
| 8 | [`Simplify`](#simplify) | General `NeutralExpr` algebraic, branch, data, lazy, and effect simplifications | `simplify.mjs` |
| 9 | [`LetRecLift`](#letreclift) | Unwrap, eta-expand, hoist properties from, and lift local `LetRec` workers | `let-rec-lift.mjs` |

*(If `LetRecLift` introduces lifted private workers, `Simplify` runs once more
before lowering.)*

### PHP AST optimization passes (`Phpurs.PhpPass.*`)

| # | Pass | Responsibility | Direct test |
| ---: | --- | --- | --- |
| 1 | [`CompactLoops`](#compactloops) | Compact eligible top-level recursive pure functions into `PhpCompactLoop` *(runs during declaration lowering)* | `compact-loops.mjs` |
| 2 | [`TailInline`](#tailinline) | Simplify terminal control flow and inline eligible leaf bodies | `tail-inline.mjs` |
| 3 | [`NullableConstructors`](#nullableconstructors) | Lower proven private empty constructors to `null` | `nullable-constructors.mjs` |
| 4 | [`CopyCleanup`](#copycleanup) | Remove redundant local copies using private-region metadata | `copy-cleanup.mjs` |
| 5 | [`ArrayRefs`](#arrayrefs) | Promote owned packed-array worker parameters to `&` references and rewrite rebuilds in place | `array-refs.mjs`, `array-refs-ownership.mjs` |
| 6 | [`HoistCafs`](#hoistcafs) | Lazily hoist closed pure subexpressions (CAFs) out of functions and TCO loops | `hoist-cafs.mjs` |
| 7 | [`TcoRecordOpt`](#tcorecordopt) | Scalarize TCO record-literal accumulators and single-clone in-place TCO record updates | `tco-record-opt.mjs` |
| 8 | [`StringCursor`](#stringcursor) | Advance an ASCII-guarded integer offset cursor in `CodeUnits` string TCO loops | `string-cursor.mjs` |
| 9 | [`OrdSpec`](#ordspec) | Specialize polymorphic `Ord` workers and closures for canonical primitive comparators | `ord-spec.mjs` |
| 10 | [`ReturnUnbox`](#returnunbox) | Unbox 2–4 field product returns via `&` out-parameters at non-escaping intra-module calls | `return-unbox.mjs` |

---

## TAST passes

### PartialBindings

- **Proves**: a producer grammar (neutral, successor, composition), a scalar unary
  callback over `Int`, distinct binder levels, and a bounded original body.
- **Rewrites**: emits private chain copies and rewrites saturated consumers.
- **Budgets**: `moduleBindings`, `groupBindings`, `inputNodes`, `successorNodes`,
  `compositionNodes`, `scanNodes`, `stateFuel`, `workerLimit`, `levelBound`.
- **Fallback**: unresolved producers and consumers remain untouched; rescans are
  idempotent.

### ThunkFusion

- **Proves**: a closed `Unit -> Int` builder forced immediately, with an integer
  literal or already-evaluated strict local seed (excluding recursive locals and
  the seed parameter).
- **Rewrites**: emits a private scalar TCO worker; dynamic depths get a private
  guard whose negative fallback invokes the original builder.
- **Budgets**: `moduleBindings`, `groupBindings`, `proofNodes`, `scanNodes`,
  `stateFuel`, `workerLimit`, `boundedDepth`, `boundedWidth`.
- **Fallback**: keeps the original builder as nested applications so rescans never
  re-fuse their own fallback.

### StateFusion

- **Proves**: a two-field `Unit`/`Int` state layout from the flattened signature
  with runtime arity 1, a zero case returning the input state with `Unit`, a
  same-module recursive modifier (with optional getter), and a closed unary `Int`
  arithmetic callback (`+`, `-`, `*` by a literal).
- **Rewrites**: emits a private scalar loop plus an `Int`-checked guard for
  dynamic depths (retaining untyped state/result so overflow behavior matches).
- **Budgets**: `moduleBindings`, `groupBindings`, `proofNodes`, `scanNodes`,
  `stateFuel`, `workerLimit`, `boundedDepth`, `boundedWidth`.
- **Fallback**: record results, value-field projections, retained `State`s,
  unknown callbacks, and foreign helpers keep their original paths.

### CallbackSpecialization

- **Proves**: a same-module generic left fold over a two-constructor recursive
  ADT (empty returns accumulator, nonempty invokes callback then recurs), agreeing
  lambda/type arities, a typed literal `Int` seed, and a known binary native `Int`
  callback (closed local arithmetic or SHA-256-verified `Data.Semiring.{intAdd,intMul}`).
- **Rewrites**: emits one private copy per fold/callback pair calling the existing
  native wrapper directly, preserving overflow checks and evaluation order.
- **Budgets**: `moduleBindings`, `groupBindings`, `dataDecls`, `proofNodes`,
  `scanNodes`, `stateFuel`, `workerLimit`, `boundedDepth`, `boundedWidth`.
- **Fallback**: invalid constructors delegate to the original fold; unknown
  callbacks and partial applications stay unchanged.

### ArrayCallbacks

- **Proves**: exact SHA-256 FFI source and signature contracts from
  `Phpurs.Foreign.Traversals` (`Data.Foldable.foldlArray`, `Data.Array.filterImpl`),
  paired with either a known native binary `Int` callback + literal `Int` seed
  (folds) or a capture-free unary lambda in the bounded scalar predicate grammar
  (filters).
- **Rewrites**: generates private PHP worker templates (indexed loop for folds,
  insertion-order `foreach` for filters) appended after `runPhpPasses`.
- **Budgets**: `moduleBindings`, `groupBindings`, `dataDecls`, `inputNodes`
  (predicate), `scanNodes`, `stateFuel`, `workerLimit`, `boundedDepth`,
  `boundedWidth`.
- **Fallback**: non-arrays, non-list PHP arrays, iterator objects, and non-`Int`
  filter elements delegate to the original FFI or closure.

### EnumRegions

- **Proves**: closed, monomorphic local ADT regions with scalar or ADT fields and
  every use inside the region (tracking private constructors, nullable empty
  constructors, and packed-array layouts).
- **Rewrites**: introduces private worker copies and private constructor layouts
  while keeping all public representations untouched.
- **Budgets**: `moduleBindings`, `groupBindings`, `regionDataDecls`,
  `regionNodes`, `constructorWidth`, `inferDepth`, `sizeDepth`, `sizeWidth`,
  `attempts`, `workerLimit`, `stateFuel`.
- **Fallback**: public constructors, higher-order uses, open layouts, externally
  passed values, and failed inferences keep the original boxed representation.

### GenericDeforest

- **Proves**: a statically known `Data.Generic.Rep.Generic` dictionary (`{ to, from }`
  mapping constructors via `OpIsTag` and direct field projections into
  `Inl`/`Inr`/`Product`/`NoArguments`) paired with a finite static
  `generic{Eq,Ord,Show}` dictionary tree (resolving local CSE'd `Let` bindings).
- **Rewrites**: compiles `genericEq`, `genericCompare`, and `genericShow` directly
  into native `OpIsTag` branch dispatch and direct field comparisons/formatting
  with zero intermediate sum/product heap allocations.
- **Budgets**: bounded dictionary-tree parse depth (`32` levels); skipped
  immediately when a module defines no `Generic` dictionary.
- **Fallback**: dynamic or unrecognized `Generic` dictionaries, custom instances,
  or depth-exceeded trees keep the original `Data.Generic.Rep` call unchanged.

### Simplify

- **Proves**: scope-safe, semantics-preserving local rewrites on `NeutralExpr`
  (tracking free/occurrence counts, purity, and local function arities across up
  to 3 fixed-point rounds):
  - immediate beta-reduction (`App (Abs ...)`, `UncurriedApp (UncurriedAbs ...)`)
    and `Let`-out-of-`App` lifting;
  - `Branch`-`App` commutation eliminating monadic continuation closures;
  - single-call `Let`-bound lambda inlining, constant/partial-app/dead-`Let`
    cleanup, and saturated `LetRec` uncurrying;
  - `Data.Ord.ord*Impl` comparison deforestation when inspected only via `OpIsTag`;
  - literal record projection, constructor-field projection, and non-escaping
    record/constructor `Let` scalar replacement;
  - `composeImpl` / `const` / `Data.Lazy` (`force`/`defer`) / empty-string length
    simplifications and `Effect.Ref` / `ST.Internal.modifyImpl` lowering to
    `PrimEffect`.
- **Rewrites**: simplified `NeutralExpr` trees and flattened top-level `Abs`
  parameters at binding boundaries.
- **Budgets**: per-binding recursion fuel `Budget.simplifyDepth` (`64`) and at
  most 3 module-level arity-convergence rounds.
- **Fallback**: impure bindings, escaping values, shadowing conflicts, or fuel
  exhaustion leave the subexpression untouched.

### LetRecLift

- **Proves**:
  1. top-level `f = let rec go = \qs -> body in go` unwrapping;
  2. top-level `f ps = [cheap pure lets / pure Abs LetRecs] in (go | \qs -> body)`
     eta-expansion to arity `|ps| + |qs|`;
  3. single constant record-property hoisting (e.g. `dict.compare`) when a free
     variable is read only through one label inside a recursive worker;
  4. non-escaping singleton and mutual (2–6 binding) local `LetRec` groups whose
     captured values can be passed as explicit parameters, excluding immediate
     single-use self-TCO loops already inlined into `goto` loops by
     `CodeGen.Expr.LetRec`.
- **Rewrites**: lifts workers top-down into module-level private bindings (so
  outer workers become top-level `Var`s before inner groups are lifted), eliminating
  per-call closure allocation and cyclic `use (&$go)` GC cycles.
- **Budgets**: mutual group size `2..6` bindings; fresh names allocated via
  `Phpurs.TastPass.Common.Names.freshPrefixFor`.
- **Fallback**: escaping closures, groups above 6 bindings, or impure prefixes
  remain local `LetRec` closures.

---

## PHP AST passes

### CompactLoops

- **Proves**: a top-level non-uncurried recursive pure function whose body flows
  through exactly one TCO loop, with captured variable sets converging to a fixed
  point and no raw PHP, tainted values, or nested closures.
- **Rewrites**: lowers the `PhpNativeFunction` into a `PhpCompactLoop` (runs
  during `CodeGen.Declarations.translatePureLoopBinding`, before `runPhpPasses`).
- **Budgets**: `compactBodyNodes`, `compactCaptures`.
- **Fallback**: raw PHP, nested closures, tainted values, or non-converging
  captures keep the standard `PhpNativeFunction`.

### TailInline

- **Proves**: a native function body composed of leaf nodes without typed PHP
  parameter/return coercions that would change boundary diagnostics.
- **Rewrites**: simplifies terminal `if`/`switch` returns and joins, and inlines
  eligible leaf bodies at bounded call sites.
- **Budgets**: `inlineBody`, `inlineCaller`.
- **Fallback**: typed public entry points, non-leaf bodies, and oversized callers
  stay unchanged.

### NullableConstructors

- **Proves**: a binary empty/payload layout for a **private** constructor whose
  complete module uses were verified by `EnumRegions`.
- **Rewrites**: lowers the empty constructor to `null` (checking `=== null` /
  `!== null` instead of `instanceof`); the payload constructor stays boxed.
- **Budgets**: `identityNodes`, `identityDepth`, `identityWidth`.
- **Fallback**: public constructors and arbitrary PHP values are never tagged or
  lowered to `null`.

### CopyCleanup

- **Proves**: expressions in a strict `pureResult` allowlist (variables, literals,
  field reads, binary/unary operators, and generated constructors) within
  allowlisted child forms, never crossing a closure or scope boundary.
- **Rewrites**: removes redundant local copies introduced by lowering or inlining
  and substitutes reads directly.
- **Budgets**: `copyNodes`, `copyDepth`, `copyWidth`.
- **Fallback**: opaque PHP, arbitrary calls, and nested closures preserve the
  local variable.

### ArrayRefs

- **Proves**: unique ownership at every call site of a private worker taking a
  packed-array parameter (last use, owned field, or consumed TCO register) and
  safe field observations prior to any rebuild, solved via a conservative
  fixpoint (`Analysis`, `CallSites`, `Decision`, `Fixpoint`, `Ownership`).
- **Rewrites**: promotes owned worker parameters to PHP `&` references and
  rewrites eligible node rebuilds into in-place array updates (`Rebuild`, `Reuse`,
  `ReuseEmit`).
- **Budgets**: bounded fixpoint and call-site ownership analysis in
  `PhpPass/ArrayRefs/Analysis.purs` and `Ownership.purs`.
- **Fallback**: live aliases, post-mutation observations, shared constructor
  children, or any unproven call site keep by-value copy semantics.

### HoistCafs

- **Proves**: closed, pure PHP subexpressions constructed from known pure modules
  inside value-taking functions (`length args > 0`) or TCO loops, verifying zero
  dependence on local parameters or mutable state.
- **Rewrites**: floats those subexpressions into lazy per-call slots (before a
  TCO loop) or function-local `static` slots (in value-taking functions), avoiding
  repeated dictionary-tree and combinator reconstruction.
- **Budgets**: structural eligibility checks in `HoistCafs/Eligibility.purs` and
  slot limits in `HoistCafs/Slots.purs`.
- **Fallback**: 0-arg `Effect` thunks (`function() { ... }`), impure calls, and
  expressions referencing local variables are never hoisted.

### TcoRecordOpt

- **Proves**: top-level TCO loops (`tco_loop_*` with no nested duplicate label and
  no `try`/`catch`) where a by-value parameter is either:
  1. a non-escaping flat/nested record literal accumulator (`Scalarize`), or
  2. updated strictly via `clone $p; $obj->k = ...; $p = $obj; goto tco_loop`
     without escaping (`InPlace`).
- **Rewrites**: unboxes leaf paths into scalar PHP locals and reconstructs the
  record once on exit (`Scalarize`), or clones `$p` once on the first iteration
  and mutates the uniquely owned copy in place on subsequent iterations while
  staging multi-field RHS reads to preserve simultaneous updates (`InPlace`).
- **Budgets**: single-loop structural verification; by-reference (`&`) parameters
  and `try`/`catch` bodies are excluded.
- **Fallback**: escaping parameters, aliased records, or dynamic property accesses
  keep the original clone-per-iteration loop.

### StringCursor

- **Proves**: a `tco_loop_*` function (no `try`/`catch`, ending with `return`)
  consuming a by-value `String` parameter exclusively via deforested
  `Data.String.CodeUnits.{uncons, drop, countPrefix, length}` without escaping
  into closures, `Nothing` branches, or post-loop code.
- **Rewrites**: prepends an ASCII fast path guarded once at entry by
  `phpurs_cu_is_ascii_prefix` that advances an integer byte offset `$__sc_off`
  over the original string (`O(N^2) -> O(N)`), devirtualizing known local unary
  predicates to `__phpurs_exact`.
- **Budgets**: linear AST scan of the single loop body (`StringCursor/Analyze.purs`).
- **Fallback**: non-ASCII inputs fall straight through to the untouched
  UTF-16-exact loop; escaping or unrecognized loops remain untouched.

### OrdSpec

- **Proves**:
  - **Phase A**: closed intra-module sets of functions (containing a loop or
    recursion) taking a comparator parameter `$c` used solely in `($c)($a, $b)`
    ordering tests (`instanceof LT/EQ/GT`) or forwarded unchanged to peer functions.
  - **Phase B**: loop functions whose leading statement extracts `$c = $dict->compare`
    and uses `$c` exclusively in `Ordering` tests.
  - **Phase C**: closure-level `$dict->compare($a, $b)` comparisons in composite
    `Ord` instances (`ordTuple`, `ordMaybe`, `ordEither`, etc.).
- **Rewrites**: emits private clones (`__phpurs_ord_native` and primitive-pair
  variants) replacing comparator calls with bit-exact native PHP `<` / `===` /
  `!==` tests (preserving numeric-string semantics) behind a single entry pointer
  identity guard against `$GLOBALS['__phpurs_ord_*_cmp']`.
- **Budgets**: closed intra-module call-graph validation in
  `OrdSpec/{Detect,Validate}.purs`.
- **Fallback**: custom `Ord` instances, escaping comparators, or non-canonical
  uses fall through to the unspecialized path with zero behavioral change.

### ReturnUnbox

- **Proves**: intra-module functions whose every return path constructs the same
  2–4 field product class (`new Cls($e0, ..., $ek)`), either directly, via a
  constant-field hoisted CAF, or by tail-forwarding another proven worker, with at
  least one intra-module call site consuming the result solely through
  `->value0 .. ->valueK` projections.
- **Rewrites**: emits a `PhpPrivateFunction` sibling
  (`<name>__phpurs_unboxed(..., &$__phpurs_ro_1, ..., &$__phpurs_ro_k)`)
  returning field 0 directly and writing fields `1..k` to `&` out-parameters, then
  rewrites non-escaping call sites (including recursive self-calls). Fixed-point
  reachability emits only clones that are actually called.
- **Budgets**: product width `2..4` fields and intra-module call-site escape
  analysis in `ReturnUnbox/{Analyze,RewriteCalls}.purs`.
- **Fallback**: escaping call sites, public callers, dynamic receivers, and
  unproven return paths continue calling the boxed original function.
