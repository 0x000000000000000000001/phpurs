# Source map

Generated from module headers by `npm run docs:source-map` (306 modules across 11 architectural layers). Do not edit by hand; `npm run check:source-map` fails when this page is stale.

## Layers

| Layer | Namespace | Modules | Responsibility |
| --- | --- | ---: | --- |
| [CLI & Orchestration](#cli-orchestration) | `Main`, `Main.*` | 16 | CLI entry points, option parsing, workspace preparation, build orchestration, watch mode, and output finalization. |
| [Core Leaf Modules](#core-leaf-modules) | `Phpurs.Budget`, `Phpurs.Hash`, `Phpurs.RuntimeNames` | 3 | Shared numeric safety valves, SHA-256 content fingerprints, and canonical PHP runtime helper identifiers available to every layer. |
| [PHP AST](#php-ast) | `Phpurs.PhpAst`, `Phpurs.PhpAst.*` | 6 | PHP AST definitions, structural traversals, free-variable memoization, AST node metrics, and mangled identifier names. |
| [Frontend](#frontend) | `Phpurs.Frontend.*` | 11 | Embedded `mu` compiler coordination, typed-module bridging, host capabilities, and Spago workspace source resolution. |
| [Whole-Program Analysis](#whole-program-analysis) | `Phpurs.Analysis.*` | 2 | Whole-program Release declaration reachability and export-demand pruning powered by `Purlog.Demand`. |
| [Foreign Function Interface](#foreign-function-interface) | `Phpurs.Foreign`, `Phpurs.Foreign.*` | 12 | Idiomatic and legacy `$exports` PHP FFI scanning, wrapper generation, and reviewed callback/traversal contracts. |
| [TAST Optimization Passes](#tast-optimization-passes) | `Phpurs.TastPass.*` | 70 | Pure typed-AST (`NeutralExpr`) optimization passes, shared pass protocol, generic deforestation, simplification, and local lambda-lifting. |
| [Code Generation](#code-generation) | `Phpurs.CodeGen`, `Phpurs.CodeGen.*` | 66 | Pass orchestration, TCO and binding-group analysis, expression lowering, primitive/ST/string intrinsics, and loop lowering. |
| [PHP AST Optimization Passes](#php-ast-optimization-passes) | `Phpurs.PhpPass.*` | 73 | Post-lowering PHP AST optimizations: terminal inlining, nullable/reference rewrites, CAF hoisting, TCO record/string cursors, `Ord` specialization, and product return unboxing. |
| [Printer & Runtime](#printer-runtime) | `Phpurs.Printer`, `Phpurs.Printer.*` | 17 | PHP expression, declaration, exact-arity, currying, entrypoint, and shared runtime rendering. |
| [Build, Cache & Parallel Execution](#build-cache-parallel-execution) | `Phpurs.Build.*` | 30 | Content-addressed module caching, input capture, output ownership manifest, Composer merging, profiling, parallel workers, and watch polling. |

## CLI & Orchestration

CLI entry points, option parsing, workspace preparation, build orchestration, watch mode, and output finalization.

| Module | Responsibility |
| --- | --- |
| [`Main`](../../src/Main.purs) | Load typed modules, invoke the optimizer and coordinate PHP file emission. |
| [`Main.Daemon`](../../src/Main/Daemon.purs) | Opt-in persistent Unix-socket build daemon (`phpurs daemon` / `phpurs --daemon`). |
| [`Main.Daemon.Snapshot`](../../src/Main/Daemon/Snapshot.purs) | Workspace snapshot, stat comparison, build identity keys, and LRU hygiene for the opt-in persistent build daemon. |
| [`Main.Generate`](../../src/Main/Generate.purs) | Restore cached modules or optimize, translate and publish fresh PHP modules. |
| [`Main.Generate.PostPbo`](../../src/Main/Generate/PostPbo.purs) | Sequential 3-stage Release Post-PBO `Purlog.Demand` driver and shared Stage 2 helpers for the JS and `--no-cache` build paths. |
| [`Main.Generate.PostPbo.Parallel`](../../src/Main/Generate/PostPbo/Parallel.purs) | Parallel 3-stage Release Post-PBO `Purlog.Demand` driver for `--no-cache` native runs and parallel sync-cache builds. |
| [`Main.GenerateNative`](../../src/Main/GenerateNative.purs) | Parallel build driver backed by the observation-driven native disk cache. |
| [`Main.GenerateNative.Emit`](../../src/Main/GenerateNative/Emit.purs) | Shared canonical arity resolution, PHP emission, and cache finalization for the native build driver (both 1-stage and 3-stage Post-PBO paths). |
| [`Main.GenerateNative.PostPbo`](../../src/Main/GenerateNative/PostPbo.purs) | 3-stage Release Post-PBO `Purlog.Demand` pipeline with incremental cache wake-up soundness for the native observation-driven disk cache. |
| [`Main.Init`](../../src/Main/Init.purs) | Scaffold a zero-dependency PureScript + idiomatic PHP 8 starter project. |
| [`Main.Inputs`](../../src/Main/Inputs.purs) | Select the typed frontend and retain input fingerprints and lazy materialization hooks for the PHP cache. |
| [`Main.Options`](../../src/Main/Options.purs) | Parsed build options shared by the Main orchestration. |
| [`Main.Outputs`](../../src/Main/Outputs.purs) | Final PHP output emission: entrypoints, bundles, runtime, and bounded cleanup of obsolete owned files. |
| [`Main.Prepare`](../../src/Main/Prepare.purs) | Capture FFI inputs, resolve package roots, build callback evidence and prepare the persistent cache for one build. |
| [`Main.Selection`](../../src/Main/Selection.purs) | Pure main selection and CoreFn import-closure helpers. |
| [`Main.Watch`](../../src/Main/Watch.purs) | Explicit foreground `--watch` mode (zero background daemon). |

## Core Leaf Modules

Shared numeric safety valves, SHA-256 content fingerprints, and canonical PHP runtime helper identifiers available to every layer.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.Budget`](../../src/Phpurs/Budget.purs) | Shared work bounds and allocation capacities. |
| [`Phpurs.Hash`](../../src/Phpurs/Hash.purs) | Content-addressed SHA-256 fingerprints shared by caching and FFI proofs. |
| [`Phpurs.RuntimeNames`](../../src/Phpurs/RuntimeNames.purs) | Canonical names of the generated PHP runtime helpers. |

## PHP AST

PHP AST definitions, structural traversals, free-variable memoization, AST node metrics, and mangled identifier names.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.PhpAst`](../../src/Phpurs/PhpAst.purs) | Defines the Abstract Syntax Tree (AST) representing PHP code. |
| [`Phpurs.PhpAst.Analysis`](../../src/Phpurs/PhpAst/Analysis.purs) | Shared CFG, liveness, variable-mention, purity, and TCO-loop analyses over `Phpurs.PhpAst`. |
| [`Phpurs.PhpAst.FreeVars`](../../src/Phpurs/PhpAst/FreeVars.purs) | Reuse exact scope-aware results for immutable TcoExpr nodes. |
| [`Phpurs.PhpAst.Metrics`](../../src/Phpurs/PhpAst/Metrics.purs) | Count occurrences in the optimized expression tree, including Typed and TypeApp wrappers, but excluding type metadata and binding/group wrappers. |
| [`Phpurs.PhpAst.Names`](../../src/Phpurs/PhpAst/Names.purs) | Mangled PHP identifier names shared across lowering, FFI, and printing. |
| [`Phpurs.PhpAst.Traversal`](../../src/Phpurs/PhpAst/Traversal.purs) | Structural PHP AST traversal. |

## Frontend

Embedded `mu` compiler coordination, typed-module bridging, host capabilities, and Spago workspace source resolution.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.Frontend.Compile`](../../src/Phpurs/Frontend/Compile.purs) | Discover, compile and lazily restore typed source modules for PHPurs. |
| [`Phpurs.Frontend.MuBridge`](../../src/Phpurs/Frontend/MuBridge.purs) | Convert Mu typed modules to PBO while retaining shared type metadata. |
| [`Phpurs.Frontend.MuHost`](../../src/Phpurs/Frontend/MuHost.purs) | Host services and native acceleration facade used by the embedded Mu frontend. |
| [`Phpurs.Frontend.MuHost.Dag`](../../src/Phpurs/Frontend/MuHost/Dag.purs) | Parallel DAG scheduling, topological planning and hashing FFI for MuHost. |
| [`Phpurs.Frontend.MuHost.Fs`](../../src/Phpurs/Frontend/MuHost/Fs.purs) | Filesystem, glob expansion, console output and async writer FFI for MuHost. |
| [`Phpurs.Frontend.MuHost.Pack`](../../src/Phpurs/Frontend/MuHost/Pack.purs) | Binary externs packfile and cold-cache storage FFI for MuHost. |
| [`Phpurs.Frontend.MuHost.Perf`](../../src/Phpurs/Frontend/MuHost/Perf.purs) | Pointer memoization, string interning, parsing and Unicode FFI for MuHost. |
| [`Phpurs.Frontend.Path`](../../src/Phpurs/Frontend/Path.purs) | Pure path normalization and order-preserving deduplication helpers. |
| [`Phpurs.Frontend.SpagoLock`](../../src/Phpurs/Frontend/SpagoLock.purs) | Decode spago.lock metadata and resolve transitive package dependencies. |
| [`Phpurs.Frontend.SpagoSources`](../../src/Phpurs/Frontend/SpagoSources.purs) | Resolve source files, FFI package roots and warning settings from Spago metadata. |
| [`Phpurs.Frontend.SpagoYaml`](../../src/Phpurs/Frontend/SpagoYaml.purs) | Extract warning filters and extra package paths from spago.yaml. |

## Whole-Program Analysis

Whole-program Release declaration reachability and export-demand pruning powered by `Purlog.Demand`.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.Analysis.PurlogDemand`](../../src/Phpurs/Analysis/PurlogDemand.purs) | Whole-program Release declaration reachability and export-demand pruning for `phpurs`, powered by the target-independent `Purlog.Demand` solver. |
| [`Phpurs.Analysis.PurlogDemand.Facts`](../../src/Phpurs/Analysis/PurlogDemand/Facts.purs) | CoreFn declaration-reference extraction, PHP FFI target scanning, and codegen/stdlib policy tables for `Phpurs.Analysis.PurlogDemand`. |

## Foreign Function Interface

Idiomatic and legacy `$exports` PHP FFI scanning, wrapper generation, and reviewed callback/traversal contracts.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.Foreign`](../../src/Phpurs/Foreign.purs) | Prepare a module's foreign exports and their public PHP calling wrappers. |
| [`Phpurs.Foreign.Conversion`](../../src/Phpurs/Foreign/Conversion.purs) | Shared foreign module types, return-value boundary conversions, signature flattening, parameter formatting, and arity-table helpers. |
| [`Phpurs.Foreign.Idiomatic`](../../src/Phpurs/Foreign/Idiomatic.purs) | Idiomatic PHP FFI bridge: maps ordinary PHP `function` / `const` files directly onto PureScript pure, `Effect`, `EffectFnAff`, and callback contracts. |
| [`Phpurs.Foreign.IdiomaticTypes`](../../src/Phpurs/Foreign/IdiomaticTypes.purs) | Contract classification, cancellation detection, declaration matching, callback adaptation, and static validation for idiomatic PHP FFI bindings. |
| [`Phpurs.Foreign.Legacy`](../../src/Phpurs/Foreign/Legacy.purs) | Generate legacy `$exports`-table PHP wrappers and exact-arity helpers. |
| [`Phpurs.Foreign.NativeCallbacks`](../../src/Phpurs/Foreign/NativeCallbacks.purs) | Evidence about native callback wrappers, separate from flattened type arity. |
| [`Phpurs.Foreign.PhpScan`](../../src/Phpurs/Foreign/PhpScan.purs) | Lightweight pure-PureScript scanner for PHP FFI source files. |
| [`Phpurs.Foreign.PhpScanDecls`](../../src/Phpurs/Foreign/PhpScanDecls.purs) | Extract top-level PHP `function` and `const` declarations, attributes, and stripped spans from a tokenized PHP FFI source stream. |
| [`Phpurs.Foreign.PhpScanNamespaces`](../../src/Phpurs/Foreign/PhpScanNamespaces.purs) | Extract unguarded external PHP namespaces referenced by an FFI file. |
| [`Phpurs.Foreign.PhpScanTokens`](../../src/Phpurs/Foreign/PhpScanTokens.purs) | Pure PHP token types, token-stream navigation, and `use`-alias resolution. |
| [`Phpurs.Foreign.Traversals`](../../src/Phpurs/Foreign/Traversals.purs) | Exact contracts for the PHP traversal bodies consumed by `ArrayCallbacks`. |
| [`Phpurs.Foreign.Wrapper`](../../src/Phpurs/Foreign/Wrapper.purs) | Shared PHP wrapper scaffolding (zero-arg getters, exact helpers, under-application fallback, and over-application tails) for foreign exports. |

## TAST Optimization Passes

Pure typed-AST (`NeutralExpr`) optimization passes, shared pass protocol, generic deforestation, simplification, and local lambda-lifting.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.TastPass.ArrayCallbacks`](../../src/Phpurs/TastPass/ArrayCallbacks.purs) | Specialize explicitly contracted FFI array traversals (`foldlArray` at a known native binary `Int` callback and `filterImpl` at a closed pure `Int` predicate) into private PHP loop templates. |
| [`Phpurs.TastPass.CallbackSpecialization`](../../src/Phpurs/TastPass/CallbackSpecialization.purs) | Specialize a proven polymorphic 2-constructor list fold at a known native binary `Int` callback (from foreign contracts or local `nativeCallback` declarations). |
| [`Phpurs.TastPass.Common.Names`](../../src/Phpurs/TastPass/Common/Names.purs) | Collision-free prefixes and naming helpers for TAST passes. |
| [`Phpurs.TastPass.Common.NeutralExpr`](../../src/Phpurs/TastPass/Common/NeutralExpr.purs) | Shared inspection and construction of the optimizer's typed expressions. |
| [`Phpurs.TastPass.Common.ScalarWorker`](../../src/Phpurs/TastPass/Common/ScalarWorker.purs) | Shared scalar loop used after a thunk, State, or counted endomorphism chain has been proven safe. |
| [`Phpurs.TastPass.Common.Scope`](../../src/Phpurs/TastPass/Common/Scope.purs) | Shared lexical scope queries, capture-avoiding traversals, substitutions, and local-availability descents across TAST passes. |
| [`Phpurs.TastPass.Common.ScopeWalk`](../../src/Phpurs/TastPass/Common/ScopeWalk.purs) | Direct, zero-closure, short-circuiting traversals over `BackendSyntax` for `Phpurs.TastPass.Common.Scope` and bounded AST size queries. |
| [`Phpurs.TastPass.CountedEndoFusion`](../../src/Phpurs/TastPass/CountedEndoFusion.purs) | Fuse closed iterated endofunction composition chains (e.g. Church-style builders and additive/multiplicative compositions applied to pure scalar `Int -> Int` callbacks) into guarded counted TCO loops. |
| [`Phpurs.TastPass.CountedEndoFusion.Discover`](../../src/Phpurs/TastPass/CountedEndoFusion/Discover.purs) | Producer discovery for `Phpurs.TastPass.CountedEndoFusion`: proves recursive base builders and additive/multiplicative compositions. |
| [`Phpurs.TastPass.CountedEndoFusion.Emit`](../../src/Phpurs/TastPass/CountedEndoFusion/Emit.purs) | Iteration-count polynomials, overflow bounds, and guarded TCO worker emission for `Phpurs.TastPass.CountedEndoFusion`. |
| [`Phpurs.TastPass.EnumRegions`](../../src/Phpurs/TastPass/EnumRegions.purs) | Closed scalar computations can use private ADT layouts. |
| [`Phpurs.TastPass.EnumRegions.Proof`](../../src/Phpurs/TastPass/EnumRegions/Proof.purs) | Proof that a closed scalar region can use private layouts. |
| [`Phpurs.TastPass.EnumRegions.Rewrite`](../../src/Phpurs/TastPass/EnumRegions/Rewrite.purs) | Apply a proven enum/nullable region: emit private layouts, constructor copies, unboxed integer enum tags, and call-site rewrites while keeping public workers and constructors untouched. |
| [`Phpurs.TastPass.EnumRegions.Types`](../../src/Phpurs/TastPass/EnumRegions/Types.purs) | Shared state for the enum-region proof and rewrite. |
| [`Phpurs.TastPass.GenericDeforest`](../../src/Phpurs/TastPass/GenericDeforest.purs) | General deforestation of `Data.Generic.Rep` typeclass derivations (`Data.Eq.Generic.genericEq`, `Data.Ord.Generic.genericCompare`, `Data.Show.Generic.genericShow`). |
| [`Phpurs.TastPass.GenericDeforest.Eq`](../../src/Phpurs/TastPass/GenericDeforest/Eq.purs) | Deforest `Data.Eq.Generic.genericEq` into direct tag and field equality checks without intermediate representation allocations. |
| [`Phpurs.TastPass.GenericDeforest.Ord`](../../src/Phpurs/TastPass/GenericDeforest/Ord.purs) | Deforest `Data.Ord.Generic.genericCompare` into direct constructor tag and field comparisons without intermediate representation allocations. |
| [`Phpurs.TastPass.GenericDeforest.Parse`](../../src/Phpurs/TastPass/GenericDeforest/Parse.purs) | Parse `Data.Generic.Rep.Generic` dictionaries into constructor-to-rep shapes for deforestation. |
| [`Phpurs.TastPass.GenericDeforest.Show`](../../src/Phpurs/TastPass/GenericDeforest/Show.purs) | Deforest `Data.Show.Generic.genericShow` into direct constructor dispatch and string formatting without intermediate representation allocations. |
| [`Phpurs.TastPass.GenericDeforest.Support`](../../src/Phpurs/TastPass/GenericDeforest/Support.purs) | Shared types, dictionary-tree parsing, representation zipping, and dictionary hoisting for generic deforestation. |
| [`Phpurs.TastPass.LetRecLift`](../../src/Phpurs/TastPass/LetRecLift.purs) | General `LetRec` unwrapping, top-level eta-expansion, single-property hoisting, and top-down singleton + mutual local lambda-lifting on `NeutralExpr`. |
| [`Phpurs.TastPass.LetRecLift.DictLift`](../../src/Phpurs/TastPass/LetRecLift/DictLift.purs) | Top-level dictionary record method lifting on `NeutralExpr`. |
| [`Phpurs.TastPass.LetRecLift.EffectFloat`](../../src/Phpurs/TastPass/LetRecLift/EffectFloat.purs) | Float `EffectDefer` wrappers out of pure-condition branches so top-level and lifted effectful functions avoid allocating per-call closures per arm. |
| [`Phpurs.TastPass.LetRecLift.EtaExpand`](../../src/Phpurs/TastPass/LetRecLift/EtaExpand.purs) | Top-level `LetRec` unwrapping and eta-expansion across cheap atomic bindings, pure `Abs`-only `LetRec` workers, partial worker applications, and pure-condition branches. |
| [`Phpurs.TastPass.LetRecLift.LocalLift`](../../src/Phpurs/TastPass/LetRecLift/LocalLift.purs) | Lambda-lifting for non-recursive local `Let`-bound lambdas whose uses are all saturated calls. |
| [`Phpurs.TastPass.LetRecLift.MutualLift`](../../src/Phpurs/TastPass/LetRecLift/MutualLift.purs) | Lambda-lifting for mutually recursive local `LetRec` binding groups of saturated workers (up to `Budget.letRecLiftMaxRounds` members). |
| [`Phpurs.TastPass.LetRecLift.PropHoist`](../../src/Phpurs/TastPass/LetRecLift/PropHoist.purs) | Hoist free variables accessed solely through a single constant record property out of a recursive worker before lifting or TCO lowering. |
| [`Phpurs.TastPass.LetRecLift.SingleLift`](../../src/Phpurs/TastPass/LetRecLift/SingleLift.purs) | Lambda-lifting for singleton local recursive `LetRec` bindings, preserving immediate single-use self-TCO loops for inline `goto` lowering. |
| [`Phpurs.TastPass.LetRecLift.Support`](../../src/Phpurs/TastPass/LetRecLift/Support.purs) | Shared state, binder utilities, substitution, and saturation helpers for `LetRec` lifting and eta-expansion. |
| [`Phpurs.TastPass.ListFusion`](../../src/Phpurs/TastPass/ListFusion.purs) | General local-list pipeline deforestation, progression-sieve fusion, and `Data.Array.rangeImpl` fold fusion: 1. Fuses `fold (optional revFilter (range lo hi))` over any local 2-ctor    singly-linked list ADT into a zero-allocation scalar TCO loop. |
| [`Phpurs.TastPass.ListFusion.ArrayRange`](../../src/Phpurs/TastPass/ListFusion/ArrayRange.purs) | Fusion of `Data.Foldable.foldlArray` over `Data.Array.filterImpl` and `Data.Array.rangeImpl` into guarded zero-allocation scalar TCO loops. |
| [`Phpurs.TastPass.ListFusion.Emit`](../../src/Phpurs/TastPass/ListFusion/Emit.purs) | Code emission for `Phpurs.TastPass.ListFusion`: 1. Pure scalar TAST TCO workers for `range -> optional revFilter -> fold` 2. Guarded packed-array progression workers (`PhpDecl`) for `sum (sieve (range lo hi))`. |
| [`Phpurs.TastPass.ListFusion.Layout`](../../src/Phpurs/TastPass/ListFusion/Layout.purs) | List ADT layout discovery, shared prefix families, and TAST matchers for `Phpurs.TastPass.ListFusion`. |
| [`Phpurs.TastPass.ListFusion.Match`](../../src/Phpurs/TastPass/ListFusion/Match.purs) | Pipeline matchers for `Phpurs.TastPass.ListFusion`: classifies local `LetRec` producers/consumers and recognizes fusible list and sieve chains. |
| [`Phpurs.TastPass.ListFusion.Recognize`](../../src/Phpurs/TastPass/ListFusion/Recognize.purs) | Recurrence recognizers for `Phpurs.TastPass.ListFusion`: descending integer range producers, reversing/stable filters, and direct folds. |
| [`Phpurs.TastPass.ListFusion.Sieve`](../../src/Phpurs/TastPass/ListFusion/Sieve.purs) | Progression-sieve recognizer for `Phpurs.TastPass.ListFusion`: proves recursive `sieve (Cons p xs) = Cons p (sieve (filter (\x -> mod x p /= 0) xs))`. |
| [`Phpurs.TastPass.PartialBindings`](../../src/Phpurs/TastPass/PartialBindings.purs) | Reuse a closure binding inside a closed, immediately consumed chain. |
| [`Phpurs.TastPass.Protocol`](../../src/Phpurs/TastPass/Protocol.purs) | Shared protocol for local optimization passes: a pure `BackendModule` rewrite that also reports the private names it introduced. |
| [`Phpurs.TastPass.Simplify`](../../src/Phpurs/TastPass/Simplify.purs) | General typed-AST simplifications on `NeutralExpr`, run up to `Budget.simplifyMaxRounds` outer fixpoint rounds while top-level arities stabilize: top-level HOF specialization, algebraic & `Record.Builder` folding, copy propagation, `Let`/`EffectBind`/`LetRec` rewrites, and branch normalizations. |
| [`Phpurs.TastPass.Simplify.Algebra`](../../src/Phpurs/TastPass/Simplify/Algebra.purs) | Application-level algebraic simplifications: beta reduction, `const` lowering, string length zero checks, fold callback eta-expansion, and known partial-application flattening. |
| [`Phpurs.TastPass.Simplify.AppDispatch`](../../src/Phpurs/TastPass/Simplify/AppDispatch.purs) | Special-application and record-let lowering dispatch for `Phpurs.TastPass.Simplify`. |
| [`Phpurs.TastPass.Simplify.Branches`](../../src/Phpurs/TastPass/Simplify/Branches.purs) | Branch simplifications: constant-condition folding, identity constructor re-wrap elimination, identity branch collapsing, and single-use `Branch` application commutation. |
| [`Phpurs.TastPass.Simplify.CaseOfCase`](../../src/Phpurs/TastPass/Simplify/CaseOfCase.purs) | Bounded, zero-duplication case-of-case commutation for `let x = Branch ... |
| [`Phpurs.TastPass.Simplify.ChurchBranch`](../../src/Phpurs/TastPass/Simplify/ChurchBranch.purs) | Multi-consumer fusion for `Let x (Branch ...) body` when `val` is a Church/Scott branch of lambdas (`\h -> h.<tag> payload`) and every use of `x` in `body` is a direct unconditional application to a static handler record (`x { ... |
| [`Phpurs.TastPass.Simplify.Compose`](../../src/Phpurs/TastPass/Simplify/Compose.purs) | Lower `Control.Semigroupoid.composeImpl` applications into direct calls and single-argument lambdas. |
| [`Phpurs.TastPass.Simplify.DataElim`](../../src/Phpurs/TastPass/Simplify/DataElim.purs) | Direct projection and non-escaping `Let` scalar replacement for record literals and saturated ADT constructors. |
| [`Phpurs.TastPass.Simplify.Effects`](../../src/Phpurs/TastPass/Simplify/Effects.purs) | Lower saturated `Effect.Ref` / `ST.Internal.modifyImpl` calls to `PrimEffect` nodes, and lower saturated monad-transformer dictionary calls (`StateT`, `ReaderT`, `ExceptT`) over concrete base monads (`Effect`, `Identity`) into direct `EffectPure` / `EffectBind` / value expressions. |
| [`Phpurs.TastPass.Simplify.Freshen`](../../src/Phpurs/TastPass/Simplify/Freshen.purs) | Monotonic binder alpha-renaming (`State Int`) for `Phpurs.TastPass.Simplify`. |
| [`Phpurs.TastPass.Simplify.Hoist`](../../src/Phpurs/TastPass/Simplify/Hoist.purs) | General TAST hoisting and scalar-replacement helpers for `Phpurs.TastPass.Simplify`: 1. Inline `Let x (Var q) body` when `x` is only called directly (turns indirect    `$GLOBALS` closure calls into direct calls / `new` constructors). |
| [`Phpurs.TastPass.Simplify.Inline`](../../src/Phpurs/TastPass/Simplify/Inline.purs) | Call-site inlining of `const`, pattern-guard failure thunks, known local partial applications, and saturated `LetRec` uncurrying. |
| [`Phpurs.TastPass.Simplify.JoinPoint`](../../src/Phpurs/TastPass/Simplify/JoinPoint.purs) | Bounded beta-reduction of small non-recursive local join-point lambdas (for example PBO pattern-match join closures called in 2..3 branches). |
| [`Phpurs.TastPass.Simplify.Lazy`](../../src/Phpurs/TastPass/Simplify/Lazy.purs) | `Data.Lazy` force/defer lowering and single-use lazy `Let` fusion. |
| [`Phpurs.TastPass.Simplify.OrdDeforest`](../../src/Phpurs/TastPass/Simplify/OrdDeforest.purs) | Deforestation of primitive `Data.Ord.ord*Impl` comparisons tested solely via `OpIsTag Data.Ordering.{LT,EQ,GT}`, including 2-level lexicographical comparisons. |
| [`Phpurs.TastPass.Simplify.ParametricCurry`](../../src/Phpurs/TastPass/Simplify/ParametricCurry.purs) | Parametric rank-2 handler-record currying using the typed IR (`ExprType`): when a function `\env run -> run { k1: \p -> e1(env, p), ..., km: \p -> em(env, p) }` invokes a universally quantified dispatcher `run :: forall r. |
| [`Phpurs.TastPass.Simplify.PartialHof`](../../src/Phpurs/TastPass/Simplify/PartialHof.purs) | Top-level partial and higher-order function specialization on `NeutralExpr`. |
| [`Phpurs.TastPass.Simplify.RecordBuilder`](../../src/Phpurs/TastPass/Simplify/RecordBuilder.purs) | Compile-time folding of linear `Record.Builder` mutations over record literals (`copyRecord`, `unsafeInsert`, `unsafeDelete`, `unsafeRename`, `unsafeModify`) into single `LitRecord` allocations. |
| [`Phpurs.TastPass.Simplify.Scope`](../../src/Phpurs/TastPass/Simplify/Scope.purs) | Simplification-specific scope helpers: binder freshening, saturation predicates, atomic safety checks, and linear-time single-occurrence descent. |
| [`Phpurs.TastPass.Simplify.SingleCall`](../../src/Phpurs/TastPass/Simplify/SingleCall.purs) | Single-use `Let`-bound lambda and pure partial constructor inlining in direct call position. |
| [`Phpurs.TastPass.Simplify.Support`](../../src/Phpurs/TastPass/Simplify/Support.purs) | Shared context, syntax inspection, and purity predicates for TAST simplification. |
| [`Phpurs.TastPass.Simplify.TopLevel`](../../src/Phpurs/TastPass/Simplify/TopLevel.purs) | Top-level binding arity discovery and outer lambda flattening for `Phpurs.TastPass.Simplify`. |
| [`Phpurs.TastPass.Simplify.Trichotomy`](../../src/Phpurs/TastPass/Simplify/Trichotomy.purs) | Trichotomy branch folding for total-order primitive comparisons (`Int`, `String`, `Char`, `Boolean`; excludes `Number` because `NaN` violates trichotomy). |
| [`Phpurs.TastPass.StateFusion`](../../src/Phpurs/TastPass/StateFusion.purs) | Immediately execute a proven State chain in a private scalar loop. |
| [`Phpurs.TastPass.StateFusion.Prove`](../../src/Phpurs/TastPass/StateFusion/Prove.purs) | Proof for an immediately executed State chain. |
| [`Phpurs.TastPass.StateFusion.Rewrite`](../../src/Phpurs/TastPass/StateFusion/Rewrite.purs) | Apply a proven State chain: private scalar workers, guards, and call-site rewrites. |
| [`Phpurs.TastPass.StateFusion.Types`](../../src/Phpurs/TastPass/StateFusion/Types.purs) | Shared types for the State-fusion proof and its rewrite. |
| [`Phpurs.TastPass.StaticSpec`](../../src/Phpurs/TastPass/StaticSpec.purs) | Same-module static specialization pass on `NeutralExpr`: 1. Specializes self-recursive functions on loop-invariant static    dictionary/record/lambda parameters into private worker-wrapper copies. |
| [`Phpurs.TastPass.StaticSpec.NonRecInline`](../../src/Phpurs/TastPass/StaticSpec/NonRecInline.purs) | Same-module non-recursive call-site inlining for higher-order CPS continuations and static dictionary arguments, plus static dictionary field projection. |
| [`Phpurs.TastPass.StaticSpec.RecSpec`](../../src/Phpurs/TastPass/StaticSpec/RecSpec.purs) | Self-recursive static-parameter worker-wrapper specialization. |
| [`Phpurs.TastPass.StaticSpec.Support`](../../src/Phpurs/TastPass/StaticSpec/Support.purs) | Shared staged-function peeling, static record dictionary extraction, purity checks, and capture-avoiding instantiation for `StaticSpec`. |
| [`Phpurs.TastPass.ThunkFusion`](../../src/Phpurs/TastPass/ThunkFusion.purs) | Fuse an immediately forced, closed chain into a scalar TCO worker. |

## Code Generation

Pass orchestration, TCO and binding-group analysis, expression lowering, primitive/ST/string intrinsics, and loop lowering.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.CodeGen`](../../src/Phpurs/CodeGen.purs) | Module compilation pipeline. |
| [`Phpurs.CodeGen.Bindings`](../../src/Phpurs/CodeGen/Bindings.purs) | Binding-group analysis: TCO environments, safe recursive initialization order and lambda flattening. |
| [`Phpurs.CodeGen.Context`](../../src/Phpurs/CodeGen/Context.purs) | Shared state of expression translation: loop scope, lexical names and evaluation position. |
| [`Phpurs.CodeGen.Declarations`](../../src/Phpurs/CodeGen/Declarations.purs) | Emit module-level constructor classes, native functions and initialized values after binding-group analysis. |
| [`Phpurs.CodeGen.Effects`](../../src/Phpurs/CodeGen/Effects.purs) | Recognize explicit effect syntax and decide whether an expression must be executed through the runtime effect helper. |
| [`Phpurs.CodeGen.Expr`](../../src/Phpurs/CodeGen/Expr.purs) | Entry point for typed-expression lowering: defers explicit effect nodes outside effect blocks and dispatches each syntax form to its rule module. |
| [`Phpurs.CodeGen.Expr.LetRec`](../../src/Phpurs/CodeGen/Expr/LetRec.purs) | Lower local `LetRec` bindings into inline TCO loops, loop closures, or mutually recursive PHP local assignments. |
| [`Phpurs.CodeGen.Expr.MaybeDeforest`](../../src/Phpurs/CodeGen/Expr/MaybeDeforest.purs) | Deforest `Data.Maybe` let-bindings produced by `Data.Array.{index,indexImpl}`, `Data.String.CodeUnits` searches and `Data.Enum.charToEnum`. |
| [`Phpurs.CodeGen.Expr.Prims`](../../src/Phpurs/CodeGen/Expr/Prims.purs) | Constructor, primitive-operator and effect rules for expression translation. |
| [`Phpurs.CodeGen.Expr.Statements`](../../src/Phpurs/CodeGen/Expr/Statements.purs) | Binding, effect and branch rules for expression translation. |
| [`Phpurs.CodeGen.Expr.Support`](../../src/Phpurs/CodeGen/Expr/Support.purs) | Pure helpers, deforest/effect utilities and the shared operand walker for expression translation. |
| [`Phpurs.CodeGen.Expr.Terms`](../../src/Phpurs/CodeGen/Expr/Terms.purs) | Expression-shaped translation rules: literals, variables, calls and closures. |
| [`Phpurs.CodeGen.Expr.UnconsDeforest`](../../src/Phpurs/CodeGen/Expr/UnconsDeforest.purs) | Deforest `Data.String.CodeUnits.uncons` let-bindings into scalar locals when only `head`/`tail` are consumed on the `Just` branch. |
| [`Phpurs.CodeGen.Expr.Update`](../../src/Phpurs/CodeGen/Expr/Update.purs) | Record-update fusion and the typed re-entry that selects it. |
| [`Phpurs.CodeGen.Intrinsics.CodeUnits`](../../src/Phpurs/CodeGen/Intrinsics/CodeUnits.purs) | Direct lowering for `Data.String.CodeUnits` intrinsic calls. |
| [`Phpurs.CodeGen.Intrinsics.Common`](../../src/Phpurs/CodeGen/Intrinsics/Common.purs) | Shared helpers for direct intrinsic lowering: simple operand binding, primitive `Data.Ord` comparison lowering and `Data.Semiring` `Int` ops. |
| [`Phpurs.CodeGen.Intrinsics.Lazy`](../../src/Phpurs/CodeGen/Intrinsics/Lazy.purs) | Direct lowering for `Data.Lazy` (`defer` and `force`) intrinsics. |
| [`Phpurs.CodeGen.Intrinsics.Primitives`](../../src/Phpurs/CodeGen/Intrinsics/Primitives.purs) | Top-level dispatch for curried primitive intrinsics across `Data.Ord`, `Data.Enum`, core constructors, `Data.Show`, `Data.Array.NonEmpty`, `Data.Int`, `Data.Number`, strings, `Data.Lazy`, and records. |
| [`Phpurs.CodeGen.Intrinsics.Record`](../../src/Phpurs/CodeGen/Intrinsics/Record.purs) | Direct lowering for `Record.Unsafe` and `Record.Builder` intrinsics. |
| [`Phpurs.CodeGen.Intrinsics.Regex`](../../src/Phpurs/CodeGen/Intrinsics/Regex.purs) | Direct lowering for `Data.String.Regex` intrinsics. |
| [`Phpurs.CodeGen.Intrinsics.STArray`](../../src/Phpurs/CodeGen/Intrinsics/STArray.purs) | Dispatch for `Data.Array.ST` operations, discarded mutator lowering, and local non-escaping `STArray` unboxing into plain PHP arrays. |
| [`Phpurs.CodeGen.Intrinsics.STArrayEscape`](../../src/Phpurs/CodeGen/Intrinsics/STArrayEscape.purs) | Escape analysis for local `Data.Array.ST` unboxing into plain PHP arrays. |
| [`Phpurs.CodeGen.Intrinsics.STArrayMaybe`](../../src/Phpurs/CodeGen/Intrinsics/STArrayMaybe.purs) | `EffectBind` `Data.Maybe` deforestation for `Data.Array.ST` (`popImpl`, `shiftImpl`, `peekImpl`). |
| [`Phpurs.CodeGen.Intrinsics.STArrayOps`](../../src/Phpurs/CodeGen/Intrinsics/STArrayOps.purs) | Low-level PHP lowering for `Data.Array.ST` operations on both unboxed local arrays and boxed `(object)["value" => ...]` `STArray` handles. |
| [`Phpurs.CodeGen.Intrinsics.Strings`](../../src/Phpurs/CodeGen/Intrinsics/Strings.purs) | Direct lowering for `Data.String.{Common, CodePoints}` (and dispatch to `Data.String.Regex`) plus algebraic fusion of `length (split sep s)`. |
| [`Phpurs.CodeGen.Intrinsics.Uncurried`](../../src/Phpurs/CodeGen/Intrinsics/Uncurried.purs) | Direct lowering for uncurried primitive intrinsics (`Record.Unsafe.Union`, `Data.Array.{unsafeIndexImpl, indexImpl}`, and uncurried `Data.Ord` impls). |
| [`Phpurs.CodeGen.Loops.ArrayLoops`](../../src/Phpurs/CodeGen/Loops/ArrayLoops.purs) | Direct PHP loop lowering and deforestation for pure `Array` and `List` traversals (`arrayMap`, `mapWithIndexArray`, `arrayBind`, `foldlArray`, `foldrArray`, `foldM`, `traverseArrayImpl`, `unfoldrArrayImpl`, `eqArray`, `eqArrayImpl`, `filterImpl`, `zipWithImpl`, `unzip`, `mapMaybe`, `anyImpl`, `allImpl`, `sort`, `sortBy`, `sortWith`, `nub`, `nubBy`, `enumFromTo`, `Data.List` `map`/`filter`/`foldl`/`zipWith`) and `composeImpl` fusion. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Compose`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Compose.purs) | Direct lowering and point-free pipeline fusion for `Control.Semigroupoid.composeImpl` (2-arg and 3-arg calls). |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Eq`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Eq.purs) | Direct PHP lowering for `Data.Eq.eqArray` dictionary calls and `Data.Eq.eqArrayImpl`, eliminating per-call dictionary and closure allocations. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Filter`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Filter.purs) | Direct PHP `while` loop lowering for array filtering and predicate scans (`filterImpl`, `mapMaybe`, `anyImpl`, `allImpl`). |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Fold`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Fold.purs) | Direct PHP `while` loop lowering for `foldlArray` (with producer fusion, `\array_sum` fast path, scalar-record replacement, and COW `snoc` pushes) and `foldrArray`, for both inline lambdas and top-level function references. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.FoldFuse`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/FoldFuse.purs) | Fused single-pass `foldlArray` producer matchers and loop emitters for `mapWithIndexArray`, `arrayMap`, and `filterImpl` (shared between direct nested calls in `Fold` and point-free `composeImpl` pipelines in `Compose`). |
| [`Phpurs.CodeGen.Loops.ArrayLoops.FoldM`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/FoldM.purs) | Direct PHP `while` loop lowering for pure `Data.Foldable.foldM` over arrays (`Either`, `Maybe`, and `Identity` monads) with short-circuit exits. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.FoldMStep`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/FoldMStep.purs) | Step-body lowering and short-circuit dispatch for pure `Data.Foldable.foldM` over arrays in `Either` and `Maybe`. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.FoldScalar`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/FoldScalar.purs) | Scalar record accumulator replacement for `Data.Foldable.foldlArray` (with parallel temp-var commits and in-place COW self-field `snoc` pushes), plus dispatch to `FoldSnoc` when the accumulator is a plain array. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.FoldSnoc`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/FoldSnoc.purs) | In-place COW `Data.Array.snoc` lowering for `Data.Foldable.foldlArray` and shared step-loop scaffolding used by `FoldScalar`. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.List`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/List.purs) | Direct PHP lowering for `Data.Enum.enumFromTo` (arrays and lists) and single-pass `Data.List` `map`/`filter` loops (with `map <<< filter` fusion). |
| [`Phpurs.CodeGen.Loops.ArrayLoops.ListFold`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/ListFold.purs) | Direct PHP `while` loop lowering for `Data.List.zipWith` and `foldl` over `Data.List` (including fusion with `zipWith` and `listMap`). |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Map`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Map.purs) | Direct PHP `while` loop lowering for `arrayMap` (with map-map fusion), `mapWithIndexArray`, and `Control.Bind.arrayBind`. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.MapVar`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/MapVar.purs) | Direct PHP `while` loop lowering for `Data.Functor.arrayMap fn xs` when `fn` is a top-level function reference, including primitive intrinsic inlining and `map toCharCode (toCharArray s)` ASCII `unpack` fusion. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Nub`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Nub.purs) | O(N) hash-based PHP lowering for `Data.Array.nub` and `Data.Array.nubBy` over primitive `Int` and `String` arrays. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Sort`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Sort.purs) | Direct PHP lowering for primitive `Data.Array.sort`/`sortBy` and stable Schwartzian `sortWith`/`sortBy` key projections via `\sort`, `\rsort`, and `\array_multisort`. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Support`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Support.purs) | Shared AST matchers, iterable-normalization helpers, list-node builders, and tuple escape analysis for `Array` and `List` loop lowering. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Traverse`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Traverse.purs) | Direct PHP `while` loop lowering and deforestation for `Data.Traversable.traverseArrayImpl` over `Maybe` and `Either` applicatives, eliminating applicative closures, per-element `Just`/`Right` boxes, and short-circuiting immediately on the first `Nothing`/`Left`. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.TraverseStep`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/TraverseStep.purs) | Step-body lowering and short-circuit dispatch for `Data.Traversable.traverseArrayImpl` over `Maybe` and `Either`. |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Unfold`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Unfold.purs) | Direct PHP `while` loop lowering and deforestation for `Data.Unfoldable.unfoldrArrayImpl`, eliminating per-element `Maybe`/`Tuple` boxes and helper closure dispatches (`isNothing`/`fromJust`/`fst`/`snd`). |
| [`Phpurs.CodeGen.Loops.ArrayLoops.Zip`](../../src/Phpurs/CodeGen/Loops/ArrayLoops/Zip.purs) | Direct PHP `while` loop lowering for array zipping and unzipping (`zipWithImpl`, tuple `zip`, and `unzip`). |
| [`Phpurs.CodeGen.Loops.Common`](../../src/Phpurs/CodeGen/Loops/Common.purs) | Shared AST helpers, runtime class names, loop-variable shadowing helpers, ADT matchers, and pure step-body walkers for `ArrayLoops`, `EffectLoops`, and `PureLoops`. |
| [`Phpurs.CodeGen.Loops.EffectLoops`](../../src/Phpurs/CodeGen/Loops/EffectLoops.purs) | Direct PHP loop and effect-block lowering for `Effect`/`ST` primitives: `forE`/`ST.for`, `foreachE`/`ST.foreach`, `whileE`/`ST.while`, `untilE`, `ST.run`, `unsafePerformEffect`, `try`, `catchException`, `tailRecM`, `foldM`, `traverseArrayImpl`, and `Foreign.Object.ST.poke`. |
| [`Phpurs.CodeGen.Loops.EffectLoops.Exceptions`](../../src/Phpurs/CodeGen/Loops/EffectLoops/Exceptions.purs) | Direct PHP `try`/`catch` lowering for `Effect.Exception.try` and `Effect.Exception.catchException` inside effect blocks. |
| [`Phpurs.CodeGen.Loops.EffectLoops.FoldM`](../../src/Phpurs/CodeGen/Loops/EffectLoops/FoldM.purs) | Direct PHP `while` loop lowering for `Data.Foldable.foldM` and `Data.Traversable.traverseArrayImpl` over arrays in `Effect` and `ST`. |
| [`Phpurs.CodeGen.Loops.EffectLoops.Iterators`](../../src/Phpurs/CodeGen/Loops/EffectLoops/Iterators.purs) | Direct PHP `while` loop lowering for imperative `Effect`/`ST` loop primitives (`forE`/`ST.for`, `foreachE`/`ST.foreach`, `whileE`/`ST.while`, `untilE`). |
| [`Phpurs.CodeGen.Loops.EffectLoops.Support`](../../src/Phpurs/CodeGen/Loops/EffectLoops/Support.purs) | Shared AST matchers and effect-statement helpers for `Effect`/`ST` loop lowering. |
| [`Phpurs.CodeGen.Loops.EffectLoops.TailRec`](../../src/Phpurs/CodeGen/Loops/EffectLoops/TailRec.purs) | Allocation-free PHP `goto`/`while` lowering for `Effect` and `ST` `tailRecM` loops (direct calls and recognized inlined `Ref` loops). |
| [`Phpurs.CodeGen.Loops.EffectLoops.TailRecMatch`](../../src/Phpurs/CodeGen/Loops/EffectLoops/TailRecMatch.purs) | Structural recognizer for inlined `Effect` and `ST` `tailRecM` loops (`untilE` / `ST.while` with a `Ref` holding `Step`), covering both direct step-function calls and PBO beta-reduced step bodies. |
| [`Phpurs.CodeGen.Loops.EffectLoops.TailRecStep`](../../src/Phpurs/CodeGen/Loops/EffectLoops/TailRecStep.purs) | Step-body lowering for inlined `Effect` and `ST` `tailRecM` loops. |
| [`Phpurs.CodeGen.Loops.PureLoops`](../../src/Phpurs/CodeGen/Loops/PureLoops.purs) | Direct PHP loop lowering for pure `Control.Monad.Rec.Class` loops (`tailRec`, `monadRecIdentity.tailRecM`, `monadRecEither.tailRecM`, `monadRecMaybe.tailRecM`), with general scalar replacement for non-escaping loop-state records. |
| [`Phpurs.CodeGen.Loops.PureLoops.State`](../../src/Phpurs/CodeGen/Loops/PureLoops/State.purs) | Scalar replacement analysis and parallel loop-state jump emission for pure `Control.Monad.Rec.Class` loops (`tailRec`, `tailRecM`). |
| [`Phpurs.CodeGen.Loops.PureLoops.Step`](../../src/Phpurs/CodeGen/Loops/PureLoops/Step.purs) | Inline step-body lowering for pure `Control.Monad.Rec.Class` loops (`tailRec`, `monadRecIdentity`, `monadRecEither`, `monadRecMaybe`). |
| [`Phpurs.CodeGen.Loops.PureLoops.Support`](../../src/Phpurs/CodeGen/Loops/PureLoops/Support.purs) | Shared loop classification and target types for pure `tailRec`/`tailRecM` loop lowering. |
| [`Phpurs.CodeGen.Loops.ScalarRecord`](../../src/Phpurs/CodeGen/Loops/ScalarRecord.purs) | Shared record-literal analysis and scalarized-field initialization helpers used across both `PureLoops` (`tailRec` state scalarization) and `ArrayLoops.FoldScalar` (record accumulator scalarization). |
| [`Phpurs.CodeGen.Operators`](../../src/Phpurs/CodeGen/Operators.purs) | Lower primitive operators to PHP expressions. |
| [`Phpurs.CodeGen.Pipeline`](../../src/Phpurs/CodeGen/Pipeline.purs) | Ordered typed-AST pass table, single-source TAST pipeline runner and per-module pass statistics. |
| [`Phpurs.CodeGen.Tco`](../../src/Phpurs/CodeGen/Tco.purs) | TCO loop helpers: detect nested loops, select a tail target, save jump arguments and emit the loop entry protocol. |
| [`Phpurs.CodeGen.TcoHelpers`](../../src/Phpurs/CodeGen/TcoHelpers.purs) | Shared TCO AST peelers, application flatteners, PHP symbol builders, dictionary predicates and common lowering fragments used across CodeGen. |
| [`Phpurs.CodeGen.Types`](../../src/Phpurs/CodeGen/Types.purs) | PHP signatures and runtime arity derived from typed optimizer expressions. |

## PHP AST Optimization Passes

Post-lowering PHP AST optimizations: terminal inlining, nullable/reference rewrites, CAF hoisting, TCO record/string cursors, `Ord` specialization, and product return unboxing.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.PhpPass.ArrayRefs`](../../src/Phpurs/PhpPass/ArrayRefs.purs) | Promote private worker parameters to PHP references when every call site |
| [`Phpurs.PhpPass.ArrayRefs.CallSites`](../../src/Phpurs/PhpPass/ArrayRefs/CallSites.purs) | Call-site discovery for array-reference promotion. |
| [`Phpurs.PhpPass.ArrayRefs.Decision`](../../src/Phpurs/PhpPass/ArrayRefs/Decision.purs) | Per-site and per-owner safety decisions. |
| [`Phpurs.PhpPass.ArrayRefs.Fixpoint`](../../src/Phpurs/PhpPass/ArrayRefs/Fixpoint.purs) | Private-parameter promotion fixpoint. |
| [`Phpurs.PhpPass.ArrayRefs.Ownership`](../../src/Phpurs/PhpPass/ArrayRefs/Ownership.purs) | Track one candidate owner's aliases and field reads through a function. |
| [`Phpurs.PhpPass.ArrayRefs.Rebuild`](../../src/Phpurs/PhpPass/ArrayRefs/Rebuild.purs) | Rewrite owned-node rebuilds (both single-node slot updates and multi-node linear tree restructurings such as rotations) into staged in-place field writes. |
| [`Phpurs.PhpPass.ArrayRefs.Reuse`](../../src/Phpurs/PhpPass/ArrayRefs/Reuse.purs) | General linear owned-node reuse for multi-node and single-node tree restructurings. |
| [`Phpurs.PhpPass.ArrayRefs.ReuseEmit`](../../src/Phpurs/PhpPass/ArrayRefs/ReuseEmit.purs) | Stage property captures, leaf temporaries, and in-place field writes for owned-node tree reuse planned by `Phpurs.PhpPass.ArrayRefs.Reuse`. |
| [`Phpurs.PhpPass.ArrayRefs.Support`](../../src/Phpurs/PhpPass/ArrayRefs/Support.purs) | Small PHP-AST helpers shared by ownership analysis and rebuild rewriting. |
| [`Phpurs.PhpPass.BranchClean`](../../src/Phpurs/PhpPass/BranchClean.purs) | General PHP-AST control-flow and branch cleanup:   1. Dead statements after unconditional `goto`/`return`/`throw`   2. Tail-branch slot elimination and simple 2-arm branch folding (`TailBranches`)   3. Hot-arm reordering and multi-arm switch/trichotomy lowering (`AdtDispatch`)   4. Path-sensitive closed-ADT `instanceof` refinement (`Refine`)   5. Acyclic TCO parameter-staging temp elimination (`TcoTemps`)   6. Copy-on-write `Data.Array.snoc` push lowering (`SnocCow`)   7. Local repeated immutable property-access CSE (`Cse`)   8. Unused label removal and entry/terminal copy compaction (`CopyCompact`) |
| [`Phpurs.PhpPass.BranchClean.AdtDispatch`](../../src/Phpurs/PhpPass/BranchClean/AdtDispatch.purs) | ADT dispatch optimizations for `Phpurs.PhpPass.BranchClean`: 1. Multi-constructor `switch ($v::class)` dispatch for >= 4 consecutive    mutually-exclusive `instanceof` arms (O(1) Zend string hash jump table,    guarded by `\is_object($v)` so non-objects still reach pattern-match fail). |
| [`Phpurs.PhpPass.BranchClean.CopyCompact`](../../src/Phpurs/PhpPass/BranchClean/CopyCompact.purs) | General PHP-AST copy compaction and 1-arm `match` statement lowering:   1. Dead `__tco_var_*` entry round-trip elimination after unused TCO label removal. |
| [`Phpurs.PhpPass.BranchClean.Cse`](../../src/Phpurs/PhpPass/BranchClean/Cse.purs) | Flow-sensitive local common-subexpression elimination for repeated immutable ADT constructor property reads (`$x->value0`, `$x->value1`, ...). |
| [`Phpurs.PhpPass.BranchClean.DeadSlots`](../../src/Phpurs/PhpPass/BranchClean/DeadSlots.purs) | Dead write-only branch-slot elimination and structured `if`/`else` lowering for `Phpurs.PhpPass.BranchClean`:   1. Drops assignments to branch slots `$__tN` that are never read (removing      dead `Data.Unit.unit` / `null` stores while preserving side-effecting      RHS calls as bare statements). |
| [`Phpurs.PhpPass.BranchClean.Refine`](../../src/Phpurs/PhpPass/BranchClean/Refine.purs) | Path-sensitive closed-ADT `instanceof` refinement for `BranchClean`. |
| [`Phpurs.PhpPass.BranchClean.SnocCow`](../../src/Phpurs/PhpPass/BranchClean/SnocCow.purs) | In-place PHP copy-on-write lowering for `Data.Array.snoc`. |
| [`Phpurs.PhpPass.BranchClean.TailBranches`](../../src/Phpurs/PhpPass/BranchClean/TailBranches.purs) | Tail-branch slot lowering and simple 2-arm branch folding for `Phpurs.PhpPass.BranchClean`:   1. Lower `$__tN = null; ... |
| [`Phpurs.PhpPass.BranchClean.TcoTemps`](../../src/Phpurs/PhpPass/BranchClean/TcoTemps.purs) | Closed-ADT constructor tables and acyclic TCO parameter-staging cleanup for `Phpurs.PhpPass.BranchClean`. |
| [`Phpurs.PhpPass.CompactLoops`](../../src/Phpurs/PhpPass/CompactLoops.purs) | Compact captured functions in a proven local flow through a single TCO loop. |
| [`Phpurs.PhpPass.CopyCleanup`](../../src/Phpurs/PhpPass/CopyCleanup.purs) | Early local copy elimination on private enum-region workers and constructors proved on the typed AST. |
| [`Phpurs.PhpPass.EffectDirect`](../../src/Phpurs/PhpPass/EffectDirect.purs) | General direct-effect lowering and small-leaf effect inlining for intra-module and cross-module `Effect`/`ST` functions. |
| [`Phpurs.PhpPass.EffectDirect.Analyze`](../../src/Phpurs/PhpPass/EffectDirect/Analyze.purs) | Candidate discovery for `Phpurs.PhpPass.EffectDirect`: finds module-level functions returning zero-arg `Effect`/`ST` thunks (both single-return and multi-return branch/prologue shapes) and identifies compact non-recursive leaves eligible for statement-level inlining. |
| [`Phpurs.PhpPass.EffectDirect.Rewrite`](../../src/Phpurs/PhpPass/EffectDirect/Rewrite.purs) | Call-site rewriting and alpha-renaming leaf inliner for `Phpurs.PhpPass.EffectDirect`. |
| [`Phpurs.PhpPass.EffectDirect.Support`](../../src/Phpurs/PhpPass/EffectDirect/Support.purs) | Shared types, call matchers, and safety predicates for `Phpurs.PhpPass.EffectDirect`. |
| [`Phpurs.PhpPass.HoistCafs`](../../src/Phpurs/PhpPass/HoistCafs.purs) | Lazy hoisting of pure closed subexpressions (CAFs) out of value-taking functions and TCO loops. |
| [`Phpurs.PhpPass.HoistCafs.Eligibility`](../../src/Phpurs/PhpPass/HoistCafs/Eligibility.purs) | Purity, closedness, and loop-presence predicates deciding which subexpressions `HoistCafs` may float into lazy CAF or LICM slots. |
| [`Phpurs.PhpPass.HoistCafs.Rewrite`](../../src/Phpurs/PhpPass/HoistCafs/Rewrite.purs) | Statement and expression rewriting for `HoistCafs`, traversing function bodies and top-level values to hoist eligible closed subexpressions. |
| [`Phpurs.PhpPass.HoistCafs.Slots`](../../src/Phpurs/PhpPass/HoistCafs/Slots.purs) | Lazy slot emission (loop-local, global-backed, and static) for `HoistCafs`. |
| [`Phpurs.PhpPass.NullableConstructors`](../../src/Phpurs/PhpPass/NullableConstructors.purs) | Layout selection is consumed by the typed region proof. |
| [`Phpurs.PhpPass.OrdSpec`](../../src/Phpurs/PhpPass/OrdSpec.purs) | General specialization of polymorphic `Ord` workers for the canonical primitive comparators (`ordInt`, `ordString`, `ordChar`, `ordBoolean`) and lexicographic primitive pair comparators (`OrdPair`). |
| [`Phpurs.PhpPass.OrdSpec.Detect`](../../src/Phpurs/PhpPass/OrdSpec/Detect.purs) | Phase A (interprocedural comparator-parameter fixpoint) and Phase B (leading `$c = ($dict)->{'compare'}` loop) detection for `OrdSpec`. |
| [`Phpurs.PhpPass.OrdSpec.Guard`](../../src/Phpurs/PhpPass/OrdSpec/Guard.purs) | Dispatch-guard insertion for `Phpurs.PhpPass.OrdSpec`: prepends single pointer-identity guards at Phase A/B entry points and hoists dispatch into 2-statement dictionary-unwrapping wrappers calling Phase A peers. |
| [`Phpurs.PhpPass.OrdSpec.Pairs`](../../src/Phpurs/PhpPass/OrdSpec/Pairs.purs) | Phase C closure-level `Ord` dictionary specialization (including lexicographic primitive pair comparators) and native/pair ordering condition synthesis for `Phpurs.PhpPass.OrdSpec`. |
| [`Phpurs.PhpPass.OrdSpec.Rewrite`](../../src/Phpurs/PhpPass/OrdSpec/Rewrite.purs) | Specialized clone construction and ordering comparison rewriting for `Phpurs.PhpPass.OrdSpec`. |
| [`Phpurs.PhpPass.OrdSpec.Subst`](../../src/Phpurs/PhpPass/OrdSpec/Subst.purs) | Ordering-result substitution (`instanceof LT/EQ/GT` -> native/pair checks) with flow-sensitive tag exclusion tracking for `Phpurs.PhpPass.OrdSpec`. |
| [`Phpurs.PhpPass.OrdSpec.Support`](../../src/Phpurs/PhpPass/OrdSpec/Support.purs) | Shared types, constants, AST predicates, mention counters, and runtime comparator guard helpers for `Phpurs.PhpPass.OrdSpec`. |
| [`Phpurs.PhpPass.OrdSpec.Validate`](../../src/Phpurs/PhpPass/OrdSpec/Validate.purs) | Comparator-use validation and peer-call scanning for `OrdSpec`. |
| [`Phpurs.PhpPass.Pipeline`](../../src/Phpurs/PhpPass/Pipeline.purs) | Ordered PHP-AST optimization pipeline and inter-pass contracts. |
| [`Phpurs.PhpPass.PropPromote`](../../src/Phpurs/PhpPass/PropPromote.purs) | General loop-invariant non-aliasing object property register promotion, read-only record/ADT LICM, and one-time `TcoRecordOpt` clone peeling for call-free TCO loops. |
| [`Phpurs.PhpPass.PropPromote.LicmAdt`](../../src/Phpurs/PhpPass/PropPromote/LicmAdt.purs) | Guarded loop-invariant ADT property hoisting for TCO traversal loops. |
| [`Phpurs.PhpPass.PropPromote.LicmProps`](../../src/Phpurs/PhpPass/PropPromote/LicmProps.purs) | Loop-invariant read-only record property hoisting for `while` and TCO loops. |
| [`Phpurs.PhpPass.PropPromote.PeelClones`](../../src/Phpurs/PhpPass/PropPromote/PeelClones.purs) | Peel one-time `if (!$__owned_*) { $obj = clone $rec; $__owned_* = true; }` guards emitted by `TcoRecordOpt.InPlace` out of TCO loops after peeling the leading 0-trip exit check. |
| [`Phpurs.PhpPass.PropPromote.PeelLicm`](../../src/Phpurs/PhpPass/PropPromote/PeelLicm.purs) | Peel one-time `HoistCafs` LICM guards (`if (!$__phpurs_licm_k_init)` / `if ($__phpurs_licm_k === null)`) out of TCO and `while` loops after peeling the leading 0-trip exit check, preserving exact 0-trip laziness and unlocking `ScalarInduction` on loops with hoisted calls. |
| [`Phpurs.PhpPass.RefScalarize`](../../src/Phpurs/PhpPass/RefScalarize.purs) | General scalar replacement for non-escaping local single-field `value` boxes (`$r = (object)["value" => $init]`), such as local `STRef`s and non-escaping `STArray` handles lowered via `EffectDirect` or `ST.Partial`. |
| [`Phpurs.PhpPass.RegexCursor`](../../src/Phpurs/PhpPass/RegexCursor.purs) | General ASCII + `\G`-anchored PCRE cursor optimization for TCO loops consuming a `String` parameter via `Data.String.Regex.phpurs_regex_match` and `Data.String.CodeUnits.{drop, length}` without O(N^2) suffix slicing or per-step `Maybe`/capture-array allocations. |
| [`Phpurs.PhpPass.RegexCursor.Analyze`](../../src/Phpurs/PhpPass/RegexCursor/Analyze.purs) | Loop analysis, capture-group extraction, and safety validation for `Phpurs.PhpPass.RegexCursor`. |
| [`Phpurs.PhpPass.ReturnUnbox`](../../src/Phpurs/PhpPass/ReturnUnbox.purs) | General return-product unboxing for intra-module workers. |
| [`Phpurs.PhpPass.ReturnUnbox.Analyze`](../../src/Phpurs/PhpPass/ReturnUnbox/Analyze.purs) | Eligibility extraction and fixed-point product-signature analysis for `Phpurs.PhpPass.ReturnUnbox`. |
| [`Phpurs.PhpPass.ReturnUnbox.CafCleanup`](../../src/Phpurs/PhpPass/ReturnUnbox/CafCleanup.purs) | Recognition and dead-code stripping of constant-field hoisted `new Cls(...)` static CAF sequences for `Phpurs.PhpPass.ReturnUnbox`. |
| [`Phpurs.PhpPass.ReturnUnbox.Project`](../../src/Phpurs/PhpPass/ReturnUnbox/Project.purs) | Projection-only use checks, variable substitution, and unboxed call-site pattern emission for `Phpurs.PhpPass.ReturnUnbox`. |
| [`Phpurs.PhpPass.ReturnUnbox.RewriteCalls`](../../src/Phpurs/PhpPass/ReturnUnbox/RewriteCalls.purs) | Non-escaping call-site rewriting (statement patterns and expression recursion) for `Phpurs.PhpPass.ReturnUnbox`. |
| [`Phpurs.PhpPass.ReturnUnbox.Support`](../../src/Phpurs/PhpPass/ReturnUnbox/Support.purs) | Shared types, constants, AST predicates, call matchers, and tracked-return variable discovery for `Phpurs.PhpPass.ReturnUnbox`. |
| [`Phpurs.PhpPass.ReturnUnbox.UnboxBody`](../../src/Phpurs/PhpPass/ReturnUnbox/UnboxBody.purs) | Unboxed worker clone construction: rewrites product return paths into field-0 return + `&` out-parameter writes, strips now-dead CAF inits, and rewrites internal non-escaping call sites. |
| [`Phpurs.PhpPass.ScalarInduction`](../../src/Phpurs/PhpPass/ScalarInduction.purs) | Guarded closed-form scalar induction (SCEV-style) lowering for pure straight-line and 2-branch constant-step integer TCO loops. |
| [`Phpurs.PhpPass.ScalarInduction.Analyze`](../../src/Phpurs/PhpPass/ScalarInduction/Analyze.purs) | Symbolic step-map construction, liveness fixpoint, exit-condition matching, and recurrence classification for `Phpurs.PhpPass.ScalarInduction`. |
| [`Phpurs.PhpPass.ScalarInduction.Emit`](../../src/Phpurs/PhpPass/ScalarInduction/Emit.purs) | Guarded closed-form code emission for `Phpurs.PhpPass.ScalarInduction`. |
| [`Phpurs.PhpPass.StArrayHoist`](../../src/Phpurs/PhpPass/StArrayHoist.purs) | General PHP-AST temporary-copy folding, null-coalesce simplification, and loop-invariant `STArray` reference and array-length hoisting. |
| [`Phpurs.PhpPass.StArrayHoist.Analyze`](../../src/Phpurs/PhpPass/StArrayHoist/Analyze.purs) | Loop-safety and array-handle aliasing analyses for `Phpurs.PhpPass.StArrayHoist`. |
| [`Phpurs.PhpPass.StArrayHoist.Fold`](../../src/Phpurs/PhpPass/StArrayHoist/Fold.purs) | Null-coalesce normalization and temporary-variable forwarding for `Phpurs.PhpPass.StArrayHoist`. |
| [`Phpurs.PhpPass.StringCursor`](../../src/Phpurs/PhpPass/StringCursor.purs) | General PHP-AST string-slice cursor and ASCII indexing optimization for TCO loops consuming `String` parameters via `Data.String.CodeUnits`:   1. `uncons`/`drop`/`countPrefix`/`length` cursor lowering: on ASCII inputs      (verified once via `phpurs_cu_is_ascii_prefix`), advances an integer      offset `$__sc_off_*` over the original string (`O(N^2) -> O(N)`),      falling back cleanly to the untouched UTF-16-exact loop on non-ASCII. |
| [`Phpurs.PhpPass.StringCursor.Analyze`](../../src/Phpurs/PhpPass/StringCursor/Analyze.purs) | Loop-shape matching, staging analysis, safety validation, and canonical `Data.String.CodeUnits` helper names for `Phpurs.PhpPass.StringCursor`. |
| [`Phpurs.PhpPass.StringCursor.AsciiIndex`](../../src/Phpurs/PhpPass/StringCursor/AsciiIndex.purs) | General ASCII fast-path hoisting for TCO loops indexing an invariant `String` parameter via `Data.String.CodeUnits.{charAt, slice, take, drop, length}`. |
| [`Phpurs.PhpPass.StringCursor.Rewrite`](../../src/Phpurs/PhpPass/StringCursor/Rewrite.purs) | Statement and expression rewriting for the ASCII fast-path loop emitted by `Phpurs.PhpPass.StringCursor`. |
| [`Phpurs.PhpPass.TailInline`](../../src/Phpurs/PhpPass/TailInline.purs) | Bounded single-pass terminal-call inlining over untyped leaf functions. |
| [`Phpurs.PhpPass.TailInline.Proof`](../../src/Phpurs/PhpPass/TailInline/Proof.purs) | Pure predicates and name scans used by tail inlining. |
| [`Phpurs.PhpPass.TailInline.Rewrite`](../../src/Phpurs/PhpPass/TailInline/Rewrite.purs) | Return simplification, leaf copy compaction, and local renaming for tail inlining. |
| [`Phpurs.PhpPass.TcoRecordOpt`](../../src/Phpurs/PhpPass/TcoRecordOpt.purs) | General PHP-AST TCO record optimizations: 1. Nested/flat record & product-constructor literal scalarization for    non-escaping TCO loop accumulators (`Scalarize`), covering both    function-level and inline `LetRec` `tco_loop_*` loops. |
| [`Phpurs.PhpPass.TcoRecordOpt.CloneScalarize`](../../src/Phpurs/PhpPass/TcoRecordOpt/CloneScalarize.purs) | Sub-pass B0 of `TcoRecordOpt`: clone-chain record scalarization for non-escaping TCO loop accumulators. |
| [`Phpurs.PhpPass.TcoRecordOpt.EffectLoop`](../../src/Phpurs/PhpPass/TcoRecordOpt/EffectLoop.purs) | General flat-record state scalarization for `Effect`/`ST` `tailRecM` loops (`tco_eff_loop_*`). |
| [`Phpurs.PhpPass.TcoRecordOpt.InPlace`](../../src/Phpurs/PhpPass/TcoRecordOpt/InPlace.purs) | Sub-pass B of `TcoRecordOpt`: unique-ownership single-clone for non-escaping TCO record updates. |
| [`Phpurs.PhpPass.TcoRecordOpt.Scalarize`](../../src/Phpurs/PhpPass/TcoRecordOpt/Scalarize.purs) | Sub-pass A of `TcoRecordOpt`: nested/flat record and product-constructor literal scalarization for non-escaping TCO loop accumulators. |
| [`Phpurs.PhpPass.TcoRecordOpt.ScalarizeShape`](../../src/Phpurs/PhpPass/TcoRecordOpt/ScalarizeShape.purs) | Recursive shape representation for `TcoRecordOpt.Scalarize`, covering both record literals (`PhpAssocArray`) and PureScript positional product constructors (`PhpNew cls args` with `value0`, `value1`, ... |
| [`Phpurs.PhpPass.TcoRecordOpt.Support`](../../src/Phpurs/PhpPass/TcoRecordOpt/Support.purs) | Shared AST predicates, exit-return variable analysis, fresh temp helpers, and tail-jump slice parsing for `Phpurs.PhpPass.TcoRecordOpt`. |

## Printer & Runtime

PHP expression, declaration, exact-arity, currying, entrypoint, and shared runtime rendering.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.Printer`](../../src/Phpurs/Printer.purs) | Public PHP printer facade. |
| [`Phpurs.Printer.Call`](../../src/Phpurs/Printer/Call.purs) | Resolve and render direct native, exact-arity and dynamic PHP calls. |
| [`Phpurs.Printer.Context`](../../src/Phpurs/Printer/Context.purs) | Printer context shared by expression rendering and declaration emission. |
| [`Phpurs.Printer.Curry`](../../src/Phpurs/Printer/Curry.purs) | Render curried PHP closures and partial-application fast paths. |
| [`Phpurs.Printer.Decl`](../../src/Phpurs/Printer/Decl.purs) | Render top-level PHP declarations and elide object-only by-reference params. |
| [`Phpurs.Printer.DeclExact`](../../src/Phpurs/Printer/DeclExact.purs) | Generate exact-arity private PHP bodies and their currying wrappers. |
| [`Phpurs.Printer.EntryPoint`](../../src/Phpurs/Printer/EntryPoint.purs) | Pure rendering of executable entrypoints. |
| [`Phpurs.Printer.Expr`](../../src/Phpurs/Printer/Expr.purs) | Render PHP expressions, calls and currying forms. |
| [`Phpurs.Printer.File`](../../src/Phpurs/Printer/File.purs) | Assemble complete PHP module files: namespace envelope, imports, runtime require, FFI preamble/body, data classes and rendered declarations. |
| [`Phpurs.Printer.ModuleScan`](../../src/Phpurs/Printer/ModuleScan.purs) | Single-pass O(N) scanner for module references in emitted PHP code, matching namespace (`A\B\`), escaped-namespace (`A\\B\\`), and global (`A_B_`) patterns without quadratic per-module substring scans. |
| [`Phpurs.Printer.Names`](../../src/Phpurs/Printer/Names.purs) | PHP names and global reads shared by the printer and declaration emitter. |
| [`Phpurs.Printer.NonCallable`](../../src/Phpurs/Printer/NonCallable.purs) | Prove when a PHP return type or statement block always yields a non-callable value so the printer can omit runtime over-application checks. |
| [`Phpurs.Printer.Partial`](../../src/Phpurs/Printer/Partial.purs) | Shared PHP parameter formatting and n-1 / n-2 partial-application fast paths used by both curried closures (`Curry`) and exact wrappers (`DeclExact`). |
| [`Phpurs.Printer.Runtime`](../../src/Phpurs/Printer/Runtime.purs) | PHP runtime assembled once per output. |
| [`Phpurs.Printer.RuntimeBoundary`](../../src/Phpurs/Printer/RuntimeBoundary.purs) | PHP runtime templates for root ABI helpers, FFI value/record conversion, foreign closure adaptation and Promise/Aff thenable bridges. |
| [`Phpurs.Printer.RuntimeFfi`](../../src/Phpurs/Printer/RuntimeFfi.purs) | Idiomatic FFI runtime helper templates: EffectFnAff runners, cooperative cancellation tokens, PHP 8 attributes, and Maybe/Either constructors. |
| [`Phpurs.Printer.Support`](../../src/Phpurs/Printer/Support.purs) | Shared printer helpers: return annotations, captures, statement blocks, return-to-goto rewriting, switch recognition and continue-level resolution. |

## Build, Cache & Parallel Execution

Content-addressed module caching, input capture, output ownership manifest, Composer merging, profiling, parallel workers, and watch polling.

| Module | Responsibility |
| --- | --- |
| [`Phpurs.Build.Cache`](../../src/Phpurs/Build/Cache.purs) | Connect a complete captured key plan to the optional module-state store. |
| [`Phpurs.Build.CacheBin`](../../src/Phpurs/Build/CacheBin.purs) | Binary wire primitives, string interning, ExprType DAG table, sectioned cache I/O, and thread-safe runtime state for the native module cache. |
| [`Phpurs.Build.CacheKey`](../../src/Phpurs/Build/CacheKey.purs) | Content keys for module-state reuse, in the builder's module order. |
| [`Phpurs.Build.CacheWire`](../../src/Phpurs/Build/CacheWire.purs) | Sectioned binary wire codecs for native module-cache metadata, PHP output payloads, PBO implementations, and per-binding content hashes. |
| [`Phpurs.Build.CacheWire.Analysis`](../../src/Phpurs/Build/CacheWire/Analysis.purs) | Binary wire codecs for PBO `BackendAnalysis`, `Usage`, `DataTypeMeta`, and `ExternImpl` records. |
| [`Phpurs.Build.CacheWire.ExprType`](../../src/Phpurs/Build/CacheWire/ExprType.purs) | Interned `ExprType` DAG binary encoder and decoder for native cache files. |
| [`Phpurs.Build.CacheWire.Primitives`](../../src/Phpurs/Build/CacheWire/Primitives.purs) | Primitive binary wire combinators shared across native cache serializers. |
| [`Phpurs.Build.CacheWire.Syntax`](../../src/Phpurs/Build/CacheWire/Syntax.purs) | Binary wire codec for `NeutralExpr` trees used by the native module cache. |
| [`Phpurs.Build.CacheWire.SyntaxOps`](../../src/Phpurs/Build/CacheWire/SyntaxOps.purs) | Binary wire codecs for PBO accessors, primitive operators, literals, effects, and binders. |
| [`Phpurs.Build.ComposerDiagnostics`](../../src/Phpurs/Build/ComposerDiagnostics.purs) | Compile-time Composer diagnostics: missing vendor/autoload.php, missing third-party package requirements, and unguarded external PHP namespaces in FFI files not covered by `vendor/composer/installed.json`. |
| [`Phpurs.Build.DaemonHost`](../../src/Phpurs/Build/DaemonHost.purs) | Low-level host FFI for the opt-in persistent Unix-socket build daemon. |
| [`Phpurs.Build.FfiDiagnostics`](../../src/Phpurs/Build/FfiDiagnostics.purs) | Compile-time diagnostics for missing PHP FFI files and idiomatic exports. |
| [`Phpurs.Build.FileEmission`](../../src/Phpurs/Build/FileEmission.purs) | Preserve generated PHP files whose UTF-8 bytes are already up to date. |
| [`Phpurs.Build.Inputs`](../../src/Phpurs/Build/Inputs.purs) | Capture each input once: the key and decoder/codegen consume the same bytes. |
| [`Phpurs.Build.Metrics`](../../src/Phpurs/Build/Metrics.purs) | Measure named build phases and return the measured result. |
| [`Phpurs.Build.ModuleCache`](../../src/Phpurs/Build/ModuleCache.purs) | Optional, versioned storage. |
| [`Phpurs.Build.ModuleState`](../../src/Phpurs/Build/ModuleState.purs) | Per-module output and one publication path for fresh and restored modules. |
| [`Phpurs.Build.NativeCache`](../../src/Phpurs/Build/NativeCache.purs) | Observation-driven persistent disk cache (v2) for the native Go host. |
| [`Phpurs.Build.NativeCache.Store`](../../src/Phpurs/Build/NativeCache/Store.purs) | Persist freshly compiled modules into sectioned v2 native cache files, recording observed external implementation, directive and arity reads. |
| [`Phpurs.Build.OutputManifest`](../../src/Phpurs/Build/OutputManifest.purs) | Track successfully emitted PHP, including restored modules, for bounded removal of obsolete compiler-owned outputs after successful finalization. |
| [`Phpurs.Build.PackagePaths`](../../src/Phpurs/Build/PackagePaths.purs) | Resolve package roots once per build for PHP FFI lookup and Composer. |
| [`Phpurs.Build.Parallel`](../../src/Phpurs/Build/Parallel.purs) | Host-backed parallelism primitives (Go goroutines on native, sequential on JS). |
| [`Phpurs.Build.PostPbo`](../../src/Phpurs/Build/PostPbo.purs) | Whole-program Post-PBO `Purlog.Demand` solving and incremental wake-up helpers shared between the JS and native 3-stage Release pipelines. |
| [`Phpurs.Build.Profile`](../../src/Phpurs/Build/Profile.purs) | Invocation-local, observational timings. |
| [`Phpurs.Build.PurmetaBudget`](../../src/Phpurs/Build/PurmetaBudget.purs) | Parse and scope PHPurs's optional PBO RAM-cache budget. |
| [`Phpurs.Build.PurmetaProfile`](../../src/Phpurs/Build/PurmetaProfile.purs) | Scope optional PBO diagnostics to one PHP optimization/emission phase. |
| [`Phpurs.Build.RewriteLimit`](../../src/Phpurs/Build/RewriteLimit.purs) | Validate the effective per-binding optimizer iteration guard once, before loading inputs, then share it between the builder and persistent keys. |
| [`Phpurs.Build.StubCache`](../../src/Phpurs/Build/StubCache.purs) | Compact binary sidecar cache of lightweight CoreFn module stubs so warm incremental builds avoid eager `mu` materialization on backend cache hits. |
| [`Phpurs.Build.WarmState`](../../src/Phpurs/Build/WarmState.purs) | Warm in-memory backend caches shared across builds within one daemon workspace. |
| [`Phpurs.Build.Watch`](../../src/Phpurs/Build/Watch.purs) | Foreground source-file watcher for `--watch` (works on JS and Go hosts). |
