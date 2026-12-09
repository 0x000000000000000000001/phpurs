# Source map

Generated from module headers by `npm run docs:source-map`. Do not edit by
hand; `npm run check:source-map` fails when this page is stale.

| Module | Responsibility |
| --- | --- |
| [`Main`](../../src/Main.purs) | Load typed modules, invoke the optimizer and coordinate PHP file emission. |
| [`Main.Generate`](../../src/Main/Generate.purs) | Restore cached modules or optimize, translate and publish fresh PHP modules. |
| [`Main.Init`](../../src/Main/Init.purs) | Scaffold a zero-dependency PureScript + idiomatic PHP 8 starter project. |
| [`Main.Inputs`](../../src/Main/Inputs.purs) | Select the typed frontend and retain input fingerprints for the PHP cache. |
| [`Main.Options`](../../src/Main/Options.purs) | Parsed build options shared by the Main orchestration. |
| [`Main.Outputs`](../../src/Main/Outputs.purs) | Final PHP output emission: entrypoints, bundles, runtime, Composer and bounded cleanup of obsolete owned files. |
| [`Main.Prepare`](../../src/Main/Prepare.purs) | Capture FFI inputs, resolve package roots, build callback evidence and prepare the persistent cache for one build. |
| [`Main.Selection`](../../src/Main/Selection.purs) | Pure main selection and CoreFn import-closure helpers. |
| [`Main.Watch`](../../src/Main/Watch.purs) | Explicit foreground `--watch` mode (zero background daemon). |
| [`Phpurs.Budget`](../../src/Phpurs/Budget.purs) | Shared work bounds and allocation capacities. |
| [`Phpurs.Build.Cache`](../../src/Phpurs/Build/Cache.purs) | Connect a complete captured key plan to the optional module-state store. |
| [`Phpurs.Build.CacheKey`](../../src/Phpurs/Build/CacheKey.purs) | Content keys for module-state reuse, in the builder's module order. |
| [`Phpurs.Build.ComposerMerge`](../../src/Phpurs/Build/ComposerMerge.purs) | Collect Composer requirements from resolved, ordered package roots. |
| [`Phpurs.Build.FileEmission`](../../src/Phpurs/Build/FileEmission.purs) | Preserve generated PHP files whose UTF-8 bytes are already up to date. |
| [`Phpurs.Build.Inputs`](../../src/Phpurs/Build/Inputs.purs) | Capture each input once: the key and decoder/codegen consume the same bytes. |
| [`Phpurs.Build.Metrics`](../../src/Phpurs/Build/Metrics.purs) | Measure named build phases and return the measured result. |
| [`Phpurs.Build.ModuleCache`](../../src/Phpurs/Build/ModuleCache.purs) | Optional, versioned storage. |
| [`Phpurs.Build.ModuleState`](../../src/Phpurs/Build/ModuleState.purs) | Per-module output and one publication path for fresh and restored modules. |
| [`Phpurs.Build.OutputManifest`](../../src/Phpurs/Build/OutputManifest.purs) | Track successfully emitted PHP, including restored modules, for bounded removal of obsolete compiler-owned outputs after successful finalization. |
| [`Phpurs.Build.PackagePaths`](../../src/Phpurs/Build/PackagePaths.purs) | Resolve package roots once per build for PHP FFI lookup and Composer. |
| [`Phpurs.Build.Parallel`](../../src/Phpurs/Build/Parallel.purs) | Host-backed parallelism primitives (Go goroutines on native, sequential on JS). |
| [`Phpurs.Build.Profile`](../../src/Phpurs/Build/Profile.purs) | Invocation-local, observational timings. |
| [`Phpurs.Build.PurmetaBudget`](../../src/Phpurs/Build/PurmetaBudget.purs) | Parse and scope PHPurs's optional PBO RAM-cache budget. |
| [`Phpurs.Build.PurmetaProfile`](../../src/Phpurs/Build/PurmetaProfile.purs) | Scope optional PBO diagnostics to one PHP optimization/emission phase. |
| [`Phpurs.Build.RewriteLimit`](../../src/Phpurs/Build/RewriteLimit.purs) | Validate the effective per-binding optimizer iteration guard once, before loading inputs, then share it between the builder and persistent keys. |
| [`Phpurs.Build.Watch`](../../src/Phpurs/Build/Watch.purs) | Foreground source-file watcher for `--watch` (works on JS and Go hosts). |
| [`Phpurs.CodeGen`](../../src/Phpurs/CodeGen.purs) | Module compilation pipeline. |
| [`Phpurs.CodeGen.Bindings`](../../src/Phpurs/CodeGen/Bindings.purs) | Binding-group analysis: TCO environments, safe recursive initialization order and lambda flattening. |
| [`Phpurs.CodeGen.Context`](../../src/Phpurs/CodeGen/Context.purs) | Shared state of expression translation: loop scope, lexical names and evaluation position. |
| [`Phpurs.CodeGen.Declarations`](../../src/Phpurs/CodeGen/Declarations.purs) | Emit module-level constructor classes, native functions and initialized values after binding-group analysis. |
| [`Phpurs.CodeGen.Effects`](../../src/Phpurs/CodeGen/Effects.purs) | Recognize explicit effect syntax and decide whether an expression must be executed through the runtime effect helper. |
| [`Phpurs.CodeGen.Expr`](../../src/Phpurs/CodeGen/Expr.purs) | Translate one typed optimizer expression while threading lexical scope, tail/effect position and temporary names through its children. |
| [`Phpurs.CodeGen.Expr.Prims`](../../src/Phpurs/CodeGen/Expr/Prims.purs) | Constructor, primitive-operator and effect rules for expression translation. |
| [`Phpurs.CodeGen.Expr.Statements`](../../src/Phpurs/CodeGen/Expr/Statements.purs) | Binding, effect and branch rules for expression translation. |
| [`Phpurs.CodeGen.Expr.Support`](../../src/Phpurs/CodeGen/Expr/Support.purs) | Pure helpers and the shared operand walker for expression translation. |
| [`Phpurs.CodeGen.Expr.Terms`](../../src/Phpurs/CodeGen/Expr/Terms.purs) | Expression-shaped translation rules: literals, variables, calls and closures. |
| [`Phpurs.CodeGen.Expr.Update`](../../src/Phpurs/CodeGen/Expr/Update.purs) | Record-update fusion and the typed re-entry that selects it. |
| [`Phpurs.CodeGen.Intrinsics.STArray`](../../src/Phpurs/CodeGen/Intrinsics/STArray.purs) | Dispatch for `Data.Array.ST` operations, `EffectBind` `Maybe` deforestation (`popImpl`, `shiftImpl`, `peekImpl`), and local non-escaping `STArray` unboxing into plain PHP arrays. |
| [`Phpurs.CodeGen.Intrinsics.STArrayEscape`](../../src/Phpurs/CodeGen/Intrinsics/STArrayEscape.purs) | Escape and usage analyses for `Data.Array.ST` unboxing and `EffectBind` `Maybe` deforestation. |
| [`Phpurs.CodeGen.Intrinsics.STArrayOps`](../../src/Phpurs/CodeGen/Intrinsics/STArrayOps.purs) | Low-level PHP lowering for `Data.Array.ST` operations on both unboxed local arrays and boxed `(object)["value" => ...]` `STArray` handles. |
| [`Phpurs.CodeGen.Intrinsics.Strings`](../../src/Phpurs/CodeGen/Intrinsics/Strings.purs) | Direct lowering for Data.String.{Regex, Common, CodePoints} intrinsics and algebraic fusion of `Data.Array.length (Data.String.Common.split ...)`. |
| [`Phpurs.CodeGen.Loops.ArrayLoops`](../../src/Phpurs/CodeGen/Loops/ArrayLoops.purs) | Direct PHP loop lowering and deforestation for pure `Array` traversals (`arrayMap`, `mapWithIndexArray`, `foldlArray`, `foldrArray`, `filterImpl`, `zipWithImpl`, `unzip`, `mapMaybe`, `anyImpl`, `allImpl`) and `Control.Semigroupoid.composeImpl` (including point-free pipeline fusion). |
| [`Phpurs.CodeGen.Loops.EffectLoops`](../../src/Phpurs/CodeGen/Loops/EffectLoops.purs) | Direct PHP loop lowering for `Effect`/`ST` loop primitives (`forE`, `foreachE`, `whileE`, `untilE`, `ST.for`, `ST.foreach`, `ST.while`, `ST.run`, `unsafePerformEffect`) and `tailRecM` loops in `Effect`/`ST`. |
| [`Phpurs.CodeGen.Loops.PureLoops`](../../src/Phpurs/CodeGen/Loops/PureLoops.purs) | Direct PHP loop lowering for pure `Control.Monad.Rec.Class` loops (`tailRec`, `monadRecIdentity.tailRecM`, `monadRecEither.tailRecM`, `monadRecMaybe.tailRecM`), with general scalar replacement for non-escaping loop-state records. |
| [`Phpurs.CodeGen.Operators`](../../src/Phpurs/CodeGen/Operators.purs) | Lower primitive operators to PHP expressions. |
| [`Phpurs.CodeGen.Pipeline`](../../src/Phpurs/CodeGen/Pipeline.purs) | Ordered module-pass table and per-module statistics. |
| [`Phpurs.CodeGen.Tco`](../../src/Phpurs/CodeGen/Tco.purs) | TCO loop helpers: detect nested loops, select a tail target, save jump arguments and emit the loop entry protocol. |
| [`Phpurs.CodeGen.Types`](../../src/Phpurs/CodeGen/Types.purs) | PHP signatures and runtime arity derived from typed optimizer expressions. |
| [`Phpurs.Foreign`](../../src/Phpurs/Foreign.purs) | Prepare a module's foreign exports and their public PHP calling wrappers. |
| [`Phpurs.Foreign.Idiomatic`](../../src/Phpurs/Foreign/Idiomatic.purs) | Idiomatic PHP FFI bridge: maps ordinary PHP `function` / `const` files directly onto PureScript pure, `Effect`, `EffectFnAff`, and callback contracts. |
| [`Phpurs.Foreign.NativeCallbacks`](../../src/Phpurs/Foreign/NativeCallbacks.purs) | Evidence about native callback wrappers, separate from flattened type arity. |
| [`Phpurs.Foreign.PhpScan`](../../src/Phpurs/Foreign/PhpScan.purs) | Lightweight pure-PureScript scanner for PHP FFI source files. |
| [`Phpurs.Foreign.Traversals`](../../src/Phpurs/Foreign/Traversals.purs) | Exact contracts for the PHP traversal bodies consumed by ArrayCallbacks. |
| [`Phpurs.Frontend.Compile`](../../src/Phpurs/Frontend/Compile.purs) | Discover, compile and restore typed source modules for the PHP backend. |
| [`Phpurs.Frontend.MuBridge`](../../src/Phpurs/Frontend/MuBridge.purs) | Convert Mu typed modules to PBO while retaining shared type metadata. |
| [`Phpurs.Frontend.MuHost`](../../src/Phpurs/Frontend/MuHost.purs) | Host services and native acceleration hooks used by the embedded Mu frontend. |
| [`Phpurs.Frontend.SpagoSources`](../../src/Phpurs/Frontend/SpagoSources.purs) | Resolve source files, FFI package roots and warning settings from Spago metadata. |
| [`Phpurs.PhpAst`](../../src/Phpurs/PhpAst.purs) | Defines the Abstract Syntax Tree (AST) representing PHP code. |
| [`Phpurs.PhpAst.FreeVars`](../../src/Phpurs/PhpAst/FreeVars.purs) | Reuse exact scope-aware results for immutable TcoExpr nodes. |
| [`Phpurs.PhpAst.Metrics`](../../src/Phpurs/PhpAst/Metrics.purs) | Count occurrences in the optimized expression tree, including Typed and TypeApp wrappers, but excluding type metadata and binding/group wrappers. |
| [`Phpurs.PhpAst.Names`](../../src/Phpurs/PhpAst/Names.purs) | Mangled PHP identifier names shared across lowering and printing. |
| [`Phpurs.PhpAst.Traversal`](../../src/Phpurs/PhpAst/Traversal.purs) | Structural PHP AST traversal. |
| [`Phpurs.PhpPass.ArrayRefs`](../../src/Phpurs/PhpPass/ArrayRefs.purs) | Promote private worker parameters to PHP references when every call site |
| [`Phpurs.PhpPass.ArrayRefs.Analysis`](../../src/Phpurs/PhpPass/ArrayRefs/Analysis.purs) | Aggregate entry points for call-site discovery, decisions and the fixpoint. |
| [`Phpurs.PhpPass.ArrayRefs.CallSites`](../../src/Phpurs/PhpPass/ArrayRefs/CallSites.purs) | Call-site discovery for array-reference promotion. |
| [`Phpurs.PhpPass.ArrayRefs.Decision`](../../src/Phpurs/PhpPass/ArrayRefs/Decision.purs) | Per-site and per-owner safety decisions. |
| [`Phpurs.PhpPass.ArrayRefs.Fixpoint`](../../src/Phpurs/PhpPass/ArrayRefs/Fixpoint.purs) | Private-parameter promotion fixpoint. |
| [`Phpurs.PhpPass.ArrayRefs.Ownership`](../../src/Phpurs/PhpPass/ArrayRefs/Ownership.purs) | Track one candidate owner's aliases and field reads through a function. |
| [`Phpurs.PhpPass.ArrayRefs.Rebuild`](../../src/Phpurs/PhpPass/ArrayRefs/Rebuild.purs) | Rewrite owned-node rebuilds (both single-node slot updates and multi-node linear tree restructurings such as rotations) into staged in-place field writes. |
| [`Phpurs.PhpPass.ArrayRefs.Support`](../../src/Phpurs/PhpPass/ArrayRefs/Support.purs) | Small PHP-AST helpers shared by ownership analysis and rebuild rewriting. |
| [`Phpurs.PhpPass.CompactLoops`](../../src/Phpurs/PhpPass/CompactLoops.purs) | Compact captured functions only in a proven local flow through one TCO loop. |
| [`Phpurs.PhpPass.CopyCleanup`](../../src/Phpurs/PhpPass/CopyCleanup.purs) | Local copy elimination after terminal inlining. |
| [`Phpurs.PhpPass.HoistCafs`](../../src/Phpurs/PhpPass/HoistCafs.purs) | Lazy hoisting of pure closed subexpressions (CAFs) out of value-taking functions and TCO loops. |
| [`Phpurs.PhpPass.NullableConstructors`](../../src/Phpurs/PhpPass/NullableConstructors.purs) | Layout selection is consumed by the typed region proof. |
| [`Phpurs.PhpPass.OrdSpec`](../../src/Phpurs/PhpPass/OrdSpec.purs) | General specialization of polymorphic `Ord` workers for the canonical primitive comparators (`ordInt`, `ordString`, `ordChar`, `ordBoolean`). |
| [`Phpurs.PhpPass.ReturnUnbox`](../../src/Phpurs/PhpPass/ReturnUnbox.purs) | General return-product unboxing for intra-module workers. |
| [`Phpurs.PhpPass.StringCursor`](../../src/Phpurs/PhpPass/StringCursor.purs) | General PHP-AST string-slice cursor optimization for TCO loops consuming a `String` parameter exclusively via `Data.String.CodeUnits.{uncons, drop, countPrefix, length}`. |
| [`Phpurs.PhpPass.TailInline`](../../src/Phpurs/PhpPass/TailInline.purs) | A single, bounded pass over native functions. |
| [`Phpurs.PhpPass.TailInline.Proof`](../../src/Phpurs/PhpPass/TailInline/Proof.purs) | Pure predicates and name scans used by tail inlining. |
| [`Phpurs.PhpPass.TailInline.Rewrite`](../../src/Phpurs/PhpPass/TailInline/Rewrite.purs) | Return simplification and local renaming for tail inlining. |
| [`Phpurs.PhpPass.TcoRecordOpt`](../../src/Phpurs/PhpPass/TcoRecordOpt.purs) | General PHP-AST TCO record optimizations: 1. |
| [`Phpurs.Printer`](../../src/Phpurs/Printer.purs) | Public PHP printer facade. |
| [`Phpurs.Printer.Context`](../../src/Phpurs/Printer/Context.purs) | Printer context shared by expression rendering and declaration emission. |
| [`Phpurs.Printer.Decl`](../../src/Phpurs/Printer/Decl.purs) | Render declarations, exact wrappers and complete PHP modules. |
| [`Phpurs.Printer.EntryPoint`](../../src/Phpurs/Printer/EntryPoint.purs) | Pure rendering of executable entrypoints. |
| [`Phpurs.Printer.Expr`](../../src/Phpurs/Printer/Expr.purs) | Render PHP expressions, calls and currying forms. |
| [`Phpurs.Printer.Names`](../../src/Phpurs/Printer/Names.purs) | PHP names and global reads shared by the printer and declaration emitter. |
| [`Phpurs.Printer.Runtime`](../../src/Phpurs/Printer/Runtime.purs) | PHP runtime assembled once per output. |
| [`Phpurs.Printer.RuntimeFfi`](../../src/Phpurs/Printer/RuntimeFfi.purs) | Idiomatic FFI runtime helpers: EffectFnAff runners, cooperative cancellation tokens, PHP 8 attributes, and Maybe/Either constructors. |
| [`Phpurs.Printer.Support`](../../src/Phpurs/Printer/Support.purs) | Pure printer helpers: return annotations, captures, curry bodies and switch recognition. |
| [`Phpurs.RuntimeNames`](../../src/Phpurs/RuntimeNames.purs) | Canonical names of the generated PHP runtime helpers. |
| [`Phpurs.TastPass.ArrayCallbacks`](../../src/Phpurs/TastPass/ArrayCallbacks.purs) | Specialize only explicitly contracted FFI traversals. |
| [`Phpurs.TastPass.CallbackSpecialization`](../../src/Phpurs/TastPass/CallbackSpecialization.purs) | Specialize a proven list fold at a known native binary Int callback. |
| [`Phpurs.TastPass.Common.Names`](../../src/Phpurs/TastPass/Common/Names.purs) | Collision-free prefixes for private workers and constructors. |
| [`Phpurs.TastPass.Common.NeutralExpr`](../../src/Phpurs/TastPass/Common/NeutralExpr.purs) | Shared inspection and construction of the optimizer's typed expressions. |
| [`Phpurs.TastPass.Common.ScalarWorker`](../../src/Phpurs/TastPass/Common/ScalarWorker.purs) | Shared scalar loop used after a thunk or State chain has been proven safe. |
| [`Phpurs.TastPass.EnumRegions`](../../src/Phpurs/TastPass/EnumRegions.purs) | Closed scalar computations can use private ADT layouts. |
| [`Phpurs.TastPass.EnumRegions.Proof`](../../src/Phpurs/TastPass/EnumRegions/Proof.purs) | Proof that a closed scalar region can use private layouts. |
| [`Phpurs.TastPass.EnumRegions.Rewrite`](../../src/Phpurs/TastPass/EnumRegions/Rewrite.purs) | Apply a proven enum region: private layouts, constructor copies and call sites. |
| [`Phpurs.TastPass.EnumRegions.Types`](../../src/Phpurs/TastPass/EnumRegions/Types.purs) | Shared state for the enum-region proof and rewrite. |
| [`Phpurs.TastPass.GenericDeforest`](../../src/Phpurs/TastPass/GenericDeforest.purs) | General deforestation of `Data.Generic.Rep` typeclass derivations (`Data.Eq.Generic.genericEq`, `Data.Ord.Generic.genericCompare`, `Data.Show.Generic.genericShow`). |
| [`Phpurs.TastPass.LetRecLift`](../../src/Phpurs/TastPass/LetRecLift.purs) | General `LetRec` unwrapping, top-level eta-expansion, single-property hoisting, and top-down singleton + mutual local lambda-lifting on `NeutralExpr`. |
| [`Phpurs.TastPass.PartialBindings`](../../src/Phpurs/TastPass/PartialBindings.purs) | Reuse a closure binding inside a closed, immediately consumed chain. |
| [`Phpurs.TastPass.Protocol`](../../src/Phpurs/TastPass/Protocol.purs) | Shared protocol for local optimization passes: a pure `BackendModule` rewrite that also reports the private names it introduced. |
| [`Phpurs.TastPass.Simplify`](../../src/Phpurs/TastPass/Simplify.purs) | General typed-AST simplifications on `NeutralExpr`: 1. |
| [`Phpurs.TastPass.StateFusion`](../../src/Phpurs/TastPass/StateFusion.purs) | Immediately execute a proven State chain in a private scalar loop. |
| [`Phpurs.TastPass.StateFusion.Prove`](../../src/Phpurs/TastPass/StateFusion/Prove.purs) | Proof for an immediately executed State chain. |
| [`Phpurs.TastPass.StateFusion.Rewrite`](../../src/Phpurs/TastPass/StateFusion/Rewrite.purs) | Apply a proven State chain: private scalar workers, guards and call-site rewrites. |
| [`Phpurs.TastPass.StateFusion.Types`](../../src/Phpurs/TastPass/StateFusion/Types.purs) | Shared types for the State-fusion proof and its rewrite. |
| [`Phpurs.TastPass.ThunkFusion`](../../src/Phpurs/TastPass/ThunkFusion.purs) | Fuse an immediately forced, closed chain into a scalar TCO worker. |
