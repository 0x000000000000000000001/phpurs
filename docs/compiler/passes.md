# Pass contract cards

Every local pass is a pure module transformation: no I/O, no mutation of input
nodes, and an explicit fallback whenever a proof or safety valve refuses the
rewrite. Numeric safety valves live in [`src/Phpurs/Budget.purs`](../../src/Phpurs/Budget.purs);
the shared TAST pass protocol lives in
[`src/Phpurs/TastPass/Protocol.purs`](../../src/Phpurs/TastPass/Protocol.purs).

Passes are listed below in their exact execution order (see
[`src/Phpurs/CodeGen/Pipeline.purs`](../../src/Phpurs/CodeGen/Pipeline.purs),
[`src/Phpurs/PhpPass/Pipeline.purs`](../../src/Phpurs/PhpPass/Pipeline.purs), and
[`pipeline.md`](pipeline.md#exact-pass-order)). TAST pass tests live under
`tests/codegen/tast/` and PHP AST pass tests live under `tests/codegen/phppass/`.

## Summary

### TAST optimization passes (`Phpurs.TastPass.*`)

| # | Pass | Responsibility | Test |
| ---: | --- | --- | --- |
| 1 | [`PartialBindings`](#partialbindings) | Reuse partial applications inside closed, immediately consumed chains | `tast/partial-bindings.mjs` |
| 2 | [`CountedEndoFusion`](#countedendofusion) | Fuse closed iterated endofunction composition chains into guarded scalar TCO loops | `tast/counted-endo-fusion.mjs` |
| 3 | [`ThunkFusion`](#thunkfusion) | Fuse immediately forced `Unit -> Int` chains into scalar TCO workers | `tast/thunk-fusion.mjs` |
| 4 | [`StateFusion`](#statefusion) | Execute proven `State` chains in private scalar loops | `tast/state-fusion.mjs` |
| 5 | [`ListFusion`](#listfusion) | Deforest local list pipelines, progression sieves, and `Data.Array.rangeImpl` folds | `tast/list-fusion.mjs` |
| 6 | [`CallbackSpecialization`](#callbackspecialization) | Specialize proven list folds for native binary `Int` callbacks | `tast/callback-specialization.mjs` |
| 7 | [`ArrayCallbacks`](#arraycallbacks) | Specialize contracted FFI `Array` folds and filters | `tast/array-callbacks.mjs` |
| 8 | [`EnumRegions`](#enumregions) | Prove closed local ADT regions and private scalar/nullable/array layouts | `tast/enum-regions.mjs`, golden `adt` |
| 9 | [`GenericDeforest`](#genericdeforest) | Deforest `Data.Generic.Rep` `genericEq`, `genericCompare`, and `genericShow` | `tast/generic-deforest.mjs` |
| 10 | [`Simplify`](#simplify) | General `NeutralExpr` algebraic, branch, Church-branch, `Record.Builder`, data, lazy, HOF, `Ord`, and effect simplifications | `tast/simplify.mjs`, `tast/simplify-ord.mjs`, `tast/static-spec-and-church.mjs` |
| 11 | [`StaticSpec`](#staticspec) | Specialize recursive workers invoked with statically known dictionary/record or closure arguments | `tast/static-spec-and-church.mjs` |
| 12 | [`LetRecLift`](#letreclift) | Unwrap, eta-expand, float effects, lift dict methods, hoist properties, and lift local `LetRec` workers | `tast/let-rec-lift.mjs` |

*(If `StaticSpec` or `LetRecLift` introduces private workers, `Simplify` runs again
before the next stage.)*

### PHP AST optimization passes (`Phpurs.PhpPass.*`)

| # | Pass | Responsibility | Test |
| ---: | --- | --- | --- |
| 1 | [`CompactLoops`](#compactloops) | Compact eligible top-level recursive pure functions into `PhpCompactLoop` *(runs during declaration lowering)* | `phppass/compact-loops.mjs` |
| 2 | [`TailInline`](#tailinline) | Simplify terminal control flow and inline eligible leaf bodies *(early `optimize` and post-clean `optimizePostClean`)* | `phppass/tail-inline.mjs` |
| 3 | [`NullableConstructors`](#nullableconstructors) | Lower proven private empty constructors to `null` | `phppass/nullable-constructors.mjs` |
| 4 | [`CopyCleanup`](#copycleanup) | Remove redundant local copies using private-region metadata | `phppass/copy-cleanup.mjs` |
| 5 | [`ArrayRefs`](#arrayrefs) | Promote owned packed-array worker parameters to `&` references and rewrite rebuilds in place | `phppass/array-refs.mjs`, `phppass/array-refs-ownership.mjs` |
| 6 | [`StArrayHoist`](#starrayhoist) | Fold temporary copies/null-coalesces (`foldFile` early) and hoist loop-invariant `STArray` refs and array lengths (`optimize` late) | `phppass/st-array-hoist.mjs` |
| 7 | [`EffectDirect`](#effectdirect) | Unwrap intra-module `Effect`/`ST` thunk functions into direct companions and inline compact leaves | `phppass/effect-direct.mjs` |
| 8 | [`TcoRecordOpt`](#tcorecordopt) | Scalarize TCO and `tco_eff_loop_*` record accumulators and single-clone in-place TCO record updates | `phppass/tco-record-opt.mjs` |
| 9 | [`HoistCafs`](#hoistcafs) | Lazily hoist closed pure subexpressions (CAFs and LICM slots) out of functions and TCO loops | `phppass/hoist-cafs.mjs` |
| 10 | [`StringCursor`](#stringcursor) | Advance an ASCII-guarded integer offset cursor in `CodeUnits` TCO loops and hoist `AsciiIndex` checks | `phppass/string-cursor.mjs` |
| 11 | [`OrdSpec`](#ordspec) | Specialize polymorphic `Ord` workers, wrappers, and closures for canonical primitive comparators and pairs | `phppass/ord-spec.mjs` |
| 12 | [`ReturnUnbox`](#returnunbox) | Unbox 2..4 field product returns via `&` out-parameters at non-escaping intra-module calls | `phppass/return-unbox.mjs` |
| 13 | [`BranchClean`](#branchclean) | Dead code, tail-branch slots, ADT switches, path-sensitive tag refinement, TCO temp removal, COW `snoc`, CSE, and copy compaction *(also re-runs conditionally after `TailInline.optimizePostClean`)* | `phppass/branch-clean.mjs`, `phppass/branch-clean-refine-tco.mjs` |
| 14 | [`RegexCursor`](#regexcursor) | Optimize cleaned `phpurs_regex_match` + `CodeUnits.drop` TCO loops into ASCII `\G`-anchored PCRE cursors | `phppass/string-regex-cursor.mjs` |
| 15 | [`PropPromote`](#proppromote) | Peel one-time clone/LICM guards, hoist read-only record/ADT fields, and promote non-aliasing loop object properties | `phppass/prop-promote.mjs` |
| 16 | [`ScalarInduction`](#scalarinduction) | Lower pure straight-line and 2-branch constant-step integer TCO loops to guarded closed forms | `phppass/scalar-induction.mjs` |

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

### CountedEndoFusion

- **Proves**: closed iterated endofunction composition chains (`Discover`), such as
  Church-style builders and additive or multiplicative compositions applied to
  pure scalar `Int -> Int` callbacks, with exact polynomial iteration counts and
  safe upper bounds (`Emit.maxSafeInput`).
- **Rewrites**: emits a private counted scalar TCO worker via
  `Common.ScalarWorker` behind a dynamic guard that preserves negative-depth and
  overflow boundaries (`checkedDepths` retains its PHP signature).
- **Budgets**: `moduleBindings`, `groupBindings`, `stateFuel`, `workerLimit`,
  `endoMaxArity`, `endoChainMaxSteps`, `boundedDepth`, `boundedWidth`.
- **Fallback**: negative depths, count overflow, non-scalar callbacks, or
  escaping closures fall back cleanly to the untouched original composition chain.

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

### ListFusion

- **Proves**:
  1. `fold (optional revFilter (range lo hi))` over any local 2-constructor
     singly-linked list ADT (`Layout`, `Match`, `Recognize`),
  2. recursive progression sieves `sum (sieve (range lo hi))` filtering
     multiples via `mod x p /= 0` (`Sieve`), and
  3. `Data.Foldable.foldlArray` over optional `Data.Array.filterImpl` and
     ascending `Data.Array.rangeImpl` (`ArrayRange`).
- **Rewrites**: emits zero-allocation scalar TCO workers in TAST (`Emit`) for
  list and array-range folds, and guarded packed-array PHP worker declarations
  (`phpWorkers`, appended after `runPhpPasses`) for bounded progression sieves.
- **Budgets**: `moduleBindings`, `groupBindings`, `dataDecls`, `stateFuel`,
  `workerLimit`, `listLayoutMaxCtors`, `progressionSieveLimit`.
- **Fallback**: descending or out-of-range bounds, escaping lists, unrecognized
  predicates/folds, or bounds above `progressionSieveLimit` fall back to the
  original PureScript pipeline.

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
- **Budgets**: `genericMaxDepth` (`32` levels); skipped immediately when a module
  defines no `Generic` dictionary.
- **Fallback**: dynamic or unrecognized `Generic` dictionaries, custom instances,
  or depth-exceeded trees keep the original `Data.Generic.Rep` call unchanged.

### Simplify

- **Proves**: scope-safe, semantics-preserving local rewrites on `NeutralExpr`
  (tracking free/occurrence counts, purity, and local function arities via
  `Common.Scope` and `Simplify.Scope` across up to `Budget.simplifyMaxRounds`
  fixpoint rounds):
  - top-level HOF specialization (`PartialHof`), outer `Abs` flattening
    (`TopLevel`), and self-recursive `Abs` floating (`Hoist`);
  - immediate beta-reduction, `const`, `composeImpl`, fold callback
    eta-expansion, empty-string length comparisons, and known partial-application
    flattening (`Algebra`, `Compose`);
  - `Branch`-`App` commutation, constant-condition folding, identity constructor
    re-wrap elimination, identity 2-constructor branch collapse, bounded
    zero-duplication case-of-case commutation, multi-consumer Church-branch
    fusion (`ChurchBranch`), compile-time `Record.Builder` folding
    (`RecordBuilder`), and total-order trichotomy folding excluding `Number`
    (`Branches`, `CaseOfCase`, `Trichotomy`);
  - single-call `Let`-bound lambda inlining, small local binding/join-point
    beta-reduction, `$pgfail` inlining, and saturated `LetRec` uncurrying
    (`Inline`, `SingleCall`, `JoinPoint`, `Hoist`);
  - `Data.Ord.ord*Impl` comparison deforestation including 2-level
    lexicographical comparisons (`OrdDeforest`);
  - literal record/constructor projection and non-escaping `Let` scalar
    replacement (`DataElim`), `Data.Lazy` force/defer fusion (`Lazy`), and
    `Effect.Ref`/`ST.Internal.modifyImpl` plus concrete monad-transformer
    (`StateT`/`ReaderT`/`ExceptT` over `Effect`/`Identity`) lowering (`Effects`).
- **Rewrites**: simplified `NeutralExpr` trees, specialized top-level HOF
  clones, and flattened top-level `Abs` parameters at binding boundaries.
- **Budgets**: `simplifyDepth`, `simplifyMaxRounds`, `joinPointMaxUses`,
  `joinPointMaxNodes`, `partialHofMaxNodes`, `partialHofMaxParams`,
  `partialHofMaxSpecializations`, `caseOfCaseMaxArms`, `caseOfCaseMaxNodes`,
  `caseOfCaseMaxAlts`, `smallInlineMaxUses`, `smallInlineMaxNodes`.
- **Fallback**: impure bindings, escaping values, shadowing conflicts, `NaN`-prone
  `Number` trichotomy, or budget exhaustion leave the subexpression untouched.

### StaticSpec

- **Proves**: call sites passing statically known record/dictionary or closed
  closure arguments to an intra-module recursive binding (preserving distinct
  `(Maybe Ident, Level)` binders via `Simplify.Freshen` and `StaticSpec.Support`).
- **Rewrites**: emits private specialized worker copies (`__phpurs_spec_*`) with
  the static arguments substituted and rewrites matching calls (up to two rounds
  interleaved with `Simplify` so dictionary projections fold directly into native
  operations).
- **Budgets**: bounded specialization count, arity, and body size via
  `Phpurs.Budget`.
- **Fallback**: dynamic arguments, escaping workers, or budget limits keep the
  original polymorphic worker call unchanged.

### LetRecLift

- **Proves**:
  1. top-level `f = let rec go = \qs -> body in go` unwrapping (`EtaExpand`);
  2. top-level `f ps = [cheap pure lets / pure Abs LetRecs] in (go | \qs -> body)`
     and partial-worker eta-expansion to arity `|ps| + |qs|` (`EtaExpand`);
  3. top-level dictionary record method lifting (`DictLift`) and `EffectDefer`
     floating out of pure-condition branches (`EffectFloat`);
  4. single constant record-property hoisting (e.g. `dict.compare`) when a free
     variable is read only through one label inside a recursive worker (`PropHoist`);
  5. non-escaping singleton (`SingleLift`) and mutual (`MutualLift`, up to
     `Budget.letRecLiftMaxRounds` bindings) local `LetRec` groups whose captured
     values can be passed as explicit parameters, excluding immediate single-use
     self-TCO loops already inlined into `goto` loops by `CodeGen.Expr.LetRec`.
- **Rewrites**: lifts workers top-down into module-level private bindings (so
  outer workers become top-level `Var`s before inner groups are lifted), eliminating
  per-call closure allocation and cyclic `use (&$go)` GC cycles.
- **Budgets**: `letRecLiftMaxFvs`, `letRecLiftMaxParams`, `letRecLiftMaxRounds`;
  fresh names allocated via `Phpurs.TastPass.Common.Names.freshPrefixFor`.
- **Fallback**: escaping closures, groups above `letRecLiftMaxRounds`, excessive
  free variables/arity, or impure prefixes remain local `LetRec` closures.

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

- **Proves**: a leaf function body (no calls, loops, or closures; may include a
  `Failed pattern match` `PhpRaw`) that unconditionally terminates
  (`Proof.terminates`) and carries no typed PHP parameter/return coercions that
  would alter boundary diagnostics. Runs in two distinct phases:
  - `optimize` (stage 1, before `hidePrivateWorker`): collects untyped leaf
    candidates from `PhpNativeFunction` / `PhpUncurriedFunction` and inlines into
    native/uncurried callers.
  - `optimizePostClean` (stage 14, after `BranchClean`): additionally admits
    `PhpPrivateFunction` callers when every call-site argument is a pure atom,
    enabling zero-copy parameter substitution and triggering a conditional second
    `BranchClean` pass when changed.
- **Rewrites**: simplifies terminal `if`/`switch` returns and joins, compacts
  leaf copies, and inlines eligible leaf bodies at bounded call sites.
- **Budgets**: `inlineBody`, `inlineCaller`, `tailInlineSettleRounds`,
  `tailInlineCleanRounds`.
- **Fallback**: typed public entry points, non-leaf bodies, non-atomic post-clean
  arguments, and oversized callers stay unchanged.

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
  packed-array or owned-node parameter (last use, owned field, or consumed TCO
  register) and safe field observations prior to any rebuild, solved via a
  conservative fixpoint (`CallSites`, `Decision`, `Fixpoint`, `Ownership`) using
  shared CFG/liveness queries from `Phpurs.PhpAst.Analysis`.
- **Rewrites**: promotes owned worker parameters to PHP `&` references and
  rewrites single-node and multi-node linear tree rebuilds (such as rotations)
  into staged in-place updates (`Rebuild`, `Reuse`, `ReuseEmit`).
- **Budgets**: `arrayRefsMaxCarrierDistance` and bounded fixpoint analysis in
  `ArrayRefs/{Fixpoint,Ownership}.purs`.
- **Fallback**: live aliases, post-mutation observations, shared constructor
  children, nulled constructors, or any unproven call site keep by-value copy
  semantics.

### StArrayHoist

- **Proves**:
  1. single-use temporary scalar copies and redundant `??` null-coalesce shapes
     (`Fold`), and
  2. single-entry loops (`PhpAst.Analysis.sliceSingleEntryTcoLoop` / `PhpWhile`)
     that access an invariant boxed `STArray` handle (`$arr->value`) or
     non-mutated plain array length (`\count($arr)`) without aliasing or
     resizing (`Analyze`).
- **Rewrites**: runs `foldFile` early (stage 6, before `EffectDirect`) to clean
  up temporary copies and coalesces, and full `optimize` late (stage 16) to fold
  remaining temporaries and hoist `&$__st_ref_* = $arr->value` references and
  loop-invariant `\count(...)` lengths before loop entry.
- **Budgets**: linear per-loop aliasing and safety analysis (`StArrayHoist/Analyze.purs`).
- **Fallback**: loops with calls that may alias or resize the array, `try`/`catch`,
  or non-single-entry control flow keep the original accesses untouched.

### EffectDirect

- **Proves**: intra-module `PhpNativeFunction` / `PhpPrivateFunction`
  declarations whose body returns a zero-argument `Effect`/`ST` thunk closure,
  with at least one intra-module call site executing the thunk immediately via
  `\phpurs_execute_effect(f(args...))` (`Analyze`).
- **Rewrites**: emits a direct `PhpPrivateFunction` companion `f__phpurs_eff`
  running the unwrapped body with zero closure allocation, rewrites immediate
  `\phpurs_execute_effect(f(...))` calls to `f__phpurs_eff(...)`, delegates `f`'s
  wrapper to `f__phpurs_eff` (dropping unreferenced private wrappers), and
  inlines compact non-recursive `f__phpurs_eff` leaves directly at statement-level
  call sites with alpha-renamed locals and labels (`Rewrite`, followed by
  `StArrayHoist.Fold`).
- **Budgets**: `effectDirectInlineMaxNodes`, `effectDirectInlineMaxCalls`.
- **Fallback**: public callers, escaping/unexecuted `Effect` values, recursive
  leaves, or oversized bodies retain the thunk wrapper or direct companion call.

### TcoRecordOpt

- **Proves**: top-level TCO loops (`tco_loop_*` with no nested duplicate label and
  no `try`/`catch`) and `Effect`/`ST` `tailRecM` loops (`tco_eff_loop_*`) where
  a by-value parameter or state variable is:
  1. a non-escaping flat/nested record literal accumulator (`Scalarize`),
  2. updated strictly via `clone $p; $obj->k = ...; $p = $obj; goto tco_loop`
     without escaping (`InPlace` and `CloneScalarize`), or
  3. a flat record state reconstructed per iteration in `tco_eff_loop_*`
     (`EffectLoop`).
- **Rewrites**: unboxes leaf paths into scalar PHP locals and reconstructs the
  record once on exit (`Scalarize`, `__srt_*`), clones `$p` once on the first
  iteration (`__owned_*`, later peeled by `PropPromote.PeelClones`) and mutates
  in place with staged simultaneous-update reads (`InPlace`), or scalarizes
  `tco_eff_loop_*` record fields with `__elt_*` staging temps (`EffectLoop`).
- **Budgets**: `scalarizeMaxLeafPaths` (`16`); by-reference (`&`) parameters and
  `try`/`catch` bodies are excluded.
- **Fallback**: escaping parameters, aliased records, excessive leaf paths, or
  dynamic property accesses keep the original clone-per-iteration loop.

### HoistCafs

- **Proves**: closed, pure PHP subexpressions constructed from known pure modules
  inside value-taking functions (`length args > 0`) or TCO loops, verifying zero
  dependence on local parameters or mutable state (`Eligibility`).
- **Rewrites**: floats those subexpressions into lazy loop-local slots
  (`$__phpurs_licm_*`, later peeled by `PropPromote.PeelLicm`) or function-local
  `static $__phpurs_caf_*` / global slots (`Slots`, stripped by
  `ReturnUnbox.CafCleanup` when dead), avoiding repeated dictionary-tree and
  combinator reconstruction.
- **Budgets**: `cafHoistMinNodes` (`4`) and structural eligibility checks in
  `HoistCafs/{Eligibility,Slots}.purs`.
- **Fallback**: 0-arg `Effect` thunks (`function() { ... }`), impure calls, and
  expressions referencing local variables are never hoisted.

### StringCursor

- **Proves**:
  1. a `tco_loop_*` function (no `try`/`catch`, ending with `return`) consuming a
     by-value `String` parameter exclusively via deforested
     `Data.String.CodeUnits.{uncons, drop, countPrefix, length}` without escaping
     into closures, `Nothing` branches, or post-loop code (`Analyze`), or
  2. a TCO loop indexing an invariant `String` parameter via
     `Data.String.CodeUnits.{charAt, slice, take, drop, length}` without
     conflicting with `RegexCursor` (`AsciiIndex`).
- **Rewrites**: prepends an ASCII fast path guarded once at entry by
  `phpurs_cu_is_ascii_prefix` (or an inline 1-slot ASCII cache) that advances an
  integer byte offset `$__sc_off` over the original string (`O(N^2) -> O(N)`),
  devirtualizing known local unary predicates to `__phpurs_exact` (`Rewrite`), or
  hoists ASCII indexing fast paths before the loop (`AsciiIndex`). Skips
  `Data.String.CodeUnits` itself.
- **Budgets**: linear AST scan of the single loop body (`StringCursor/Analyze.purs`).
- **Fallback**: non-ASCII inputs fall straight through to the untouched
  UTF-16-exact loop; escaping, regex-driven, or unrecognized loops remain untouched.

### OrdSpec

- **Proves**:
  - **Phase A**: closed intra-module sets of functions (containing a loop or
    recursion) taking a comparator parameter `$c` used solely in `($c)($a, $b)`
    ordering tests (`instanceof LT/EQ/GT`) or forwarded unchanged to peer functions
    (`Detect`, `Validate`).
  - **Phase B**: loop functions whose leading statement extracts `$c = $dict->compare`
    and uses `$c` exclusively in `Ordering` tests (`Detect`).
  - **Phase C**: closure-level `$dict->compare($a, $b)` comparisons in composite
    `Ord` instances (`ordTuple`, `ordMaybe`, `ordEither`, etc.), including
    lexicographic primitive pair comparators (`OrdPair`, `Pairs`).
- **Rewrites**: emits private clones (`__phpurs_ord_native` and primitive-pair
  variants, `Rewrite`, `Subst`) replacing comparator calls with bit-exact native
  PHP `<` / `===` / `!==` tests (preserving numeric-string semantics) behind a
  single entry pointer-identity guard (`Guard`, including wrapper dispatch
  hoisting) against `$GLOBALS['__phpurs_ord_*_cmp']`.
- **Budgets**: closed intra-module call-graph validation in
  `OrdSpec/{Detect,Validate}.purs`.
- **Fallback**: custom `Ord` instances, escaping comparators, or non-canonical
  uses fall through to the unspecialized path with zero behavioral change.

### ReturnUnbox

- **Proves**: intra-module functions whose every return path constructs the same
  2..4 field product class (`new Cls($e0, ..., $ek)`), either directly, via a
  constant-field hoisted CAF (`CafCleanup`), or by tail-forwarding another proven
  worker, with at least one intra-module call site consuming the result solely
  through `->value0 .. ->valueK` projections (`Analyze`, `Project`).
- **Rewrites**: emits a `PhpPrivateFunction` sibling
  (`<name>__phpurs_unboxed(..., &$__phpurs_ro_1, ..., &$__phpurs_ro_k)`)
  returning field 0 directly and writing fields `1..k` to `&` out-parameters
  (`UnboxBody`), strips dead `static $__phpurs_caf_*` inits, and rewrites
  non-escaping call sites including recursive self-calls (`RewriteCalls`).
  Fixed-point reachability emits only clones that are actually called.
- **Budgets**: `returnUnboxMinFields` (`2`), `returnUnboxMaxFields` (`4`), and
  intra-module escape analysis in `ReturnUnbox/{Analyze,RewriteCalls}.purs`.
- **Fallback**: escaping call sites, public callers, dynamic receivers, and
  unproven return paths continue calling the boxed original function.

### BranchClean

- **Proves**: local CFG and closed-ADT invariants across function bodies using
  `Phpurs.PhpAst.Analysis` and the module's `ClosedAdtMap` (plus known stdlib
  closed ADTs):
  1. unreachable statements after unconditional `goto`/`return`/`throw`;
  2. tail-branch result slots (including multi-assignment `ReturnUnbox` out-params)
     and simple 2-arm branches (`TailBranches`);
  3. consecutive mutually exclusive `instanceof` chains (`>= Budget.adtSwitchMinArms`),
     hot-arm ordering, and trichotomy folds (`AdtDispatch`);
  4. path-sensitive closed-ADT tag facts and variable-reassignment invalidation
     (`Refine`);
  5. acyclic `__tco_*`/`__elt_*`/`__srt_*` staging temporaries (`TcoTemps`);
  6. non-aliasing `Data.Array.snoc` calls outside `Data.Array` itself (`SnocCow`);
  7. repeated local immutable ADT property reads (`Cse`);
  8. unused labels, dead `__tco_var_*` entry round-trips, terminal copy
     compaction, and 1-arm `match` statements (`CopyCompact`).
- **Rewrites**: eliminates redundant slots, branches, staging copies, and
  property reads, emits O(1) `\is_object($v)`-guarded `switch ($v::class)`
  tables, and lowers safe `snoc` calls to in-place COW pushes. Runs again
  conditionally if `TailInline.optimizePostClean` changes the file.
- **Budgets**: `adtSwitchMinArms` (`4`) and local block-scoped liveness/purity
  checks across `BranchClean/*.purs`.
- **Fallback**: by-reference (`&`) parameters, aliasing expressions, open/unknown
  ADTs, or non-object discriminants preserve original checks and copies.

### RegexCursor

- **Proves**: a cleaned `tco_loop_*` function (no `try`/`catch`, ending with
  `return`/`throw`) consuming a by-value `String` parameter via
  `Data.String.Regex.phpurs_regex_match` and `Data.String.CodeUnits.{drop, length}`
  with a safe, non-escaping match/capture pattern (`Analyze`). Runs after
  `BranchClean` once intermediate branch slots and staging temps are gone.
- **Rewrites**: prepends an ASCII-guarded cursor path (`phpurs_cu_is_ascii_prefix`)
  using `\G`-anchored PCRE matches at an integer byte offset, eliminating O(N^2)
  suffix slicing and per-step `Maybe`/capture-array allocations.
- **Budgets**: single-loop structural verification in `RegexCursor/Analyze.purs`.
- **Fallback**: non-ASCII inputs, unsafe regex flags/anchors, or escaping match
  values fall back to the untouched UTF-16-exact loop.

### PropPromote

- **Proves**:
  1. one-time `if (!$__owned_*) { $obj = clone $rec; $__owned_* = true; }`
     guards from `TcoRecordOpt.InPlace` (`PeelClones`) and one-time `HoistCafs`
     `$__phpurs_licm_*` init guards (`PeelLicm`) inside TCO or `while` loops with
     a leading 0-trip exit check;
  2. read-only loop-invariant record properties (`LicmProps`) and depth 1..2
     invariant ADT properties (`LicmAdt`) in TCO/`while` loops;
  3. properties of a single non-aliasing invariant object inside a call-free
     single-entry TCO loop (`PropPromote`).
- **Rewrites**: peels leading 0-trip exit checks so one-time clones and LICM
  inits run once outside the loop (preserving exact 0-trip laziness and unlocking
  `ScalarInduction`), hoists read-only record/ADT fields before the loop, and
  promotes non-aliasing mutable object properties into scalar registers with
  writeback on loop exit.
- **Budgets**: single-entry loop and non-aliasing checks using `PhpAst.Analysis`.
- **Fallback**: 0-trip loops without a safe exit guard, aliased or escaping
  objects, or call-containing loops remain untouched.

### ScalarInduction

- **Proves**: pure straight-line and 2-branch constant-step integer single-entry
  TCO loops (`Analyze`) whose live exit variables match one of four recurrence
  classes: `LinearAdd`/`LinearSub` (`$v = $v +/- $delta`), `ArithSeries`
  (`$v = $v +/- $iv`), `FilteredSeries` (`$v = ($iv % m === r) ? ($v +/- $iv) : $v`),
  or `LastWrite` (`$v = f($iv)`).
- **Rewrites**: prepends a guarded O(1) closed-form computation (`Emit`) ahead of
  the loop.
- **Budgets**: symbolic step-map and liveness fixpoint over a single TCO loop in
  `ScalarInduction/Analyze.purs`.
- **Fallback**: non-integer inputs, wrong step signs, unsupported recurrences, or
  potential 64-bit signed integer overflow fall through cleanly to the original
  TCO loop.
