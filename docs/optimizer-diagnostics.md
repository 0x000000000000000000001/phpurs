# Optimizer counts and rewrite limit

## AST-node counts

`--verbose` prints `Generating PHP code for <Module> (Total AST Nodes: <N>)` for
each freshly optimized module. `N` is the total number of expression occurrences
across all top-level binding groups of the optimized `BackendModule` before PHP
translation (both recursive and non-recursive groups contribute).

Every `BackendSyntax` node contributes one, including `Typed`, `TypeApp`,
`PrimUndefined`, `Fail`, and constructor definitions. All expression children
contribute recursively: array/record elements, record update values, call heads
and arguments, local bindings and bodies, branch conditions/results/fallbacks,
primitive operator operands, reference-effect operands, and constructor fields.

Types, identifiers, binder lists, field labels, binding-group containers, and FFI
source text are metadata rather than expression nodes. Sharing an expression
object in two tree positions counts both occurrences. This is an optimized PBO
expression count, distinct from source CoreFn size, generated PHP size, or PBO's
internal optimization-cost analysis.

`Phpurs.PhpAst.Metrics` uses PBO's complete `Foldable BackendSyntax` child
enumeration with a tail-recursive list worklist, avoiding recursion depth
proportional to tree depth and preventing stack overflow on wide nodes.
Regression inputs cover 100,000 nested wrapper pairs, array elements, record
fields, call arguments, and branch pairs.

The traversal and progress lines are skipped without `--verbose`, and on
persistent module-state cache hits. With `--profile-build`, counting and logging
are recorded in the `diagnostics` interval (see [build profiling](build-profile.md)).

## Rewrite limit

```sh
phpurs --main App.Main --bundle --rewrite-limit 10000
phpurs --main App.Main --bundle --no-cache --rewrite-limit=100
```

The default is **10,000**. Both spellings accept decimal digits in the positive
PureScript `Int` range (**1 to 2,147,483,647**); leading zeroes are accepted.
Missing values, zero, negative numbers, fractions, exponents, hex, and
out-of-range integers fail before input loading or emission. The first occurrence
wins, including when both spellings are mixed, and Spago's space-grouped backend
arguments are supported.

PHPurs forwards this value to PBO's `rewriteLimit` builder option, which caps
rewrite iterations per top-level binding. Exhausting the guard throws
`<Module>.<binding>: Possible infinite optimization loop.`—a low limit can
reject a terminating optimization rather than returning a partially optimized
binding. It is not an AST-node budget, total rewrite counter, or wall-clock
timeout.

The validated effective value is shared by the builder and the persistent
cache-key context (`Phpurs.Build.CacheKey`): changing it partitions cache reuse
across the graph, while equivalent spellings (including the explicit default)
share keys. `--no-cache` enforces the same guard without reading or writing
cached states. See [cache keys](cache.md).

## Measured default

The [rewrite-tradeoff comparison](../audit/2026-10-05/rewrite-tradeoff/report.md)
retains **10,000**:

- The frozen 2,684-module corpus required at most **11 passes per binding** (and
  failed at guard 10).
- The 306-module benchmark graph required at most **8 passes per binding** (and
  failed at guard 7).
- Above the convergence threshold, PBO performs identical work, emits identical
  PHP bytes, and shows no timing advantage from a tighter limit.

The default therefore provides convergence headroom without runtime or code-size
tradeoffs.

## Validation

- `tests/codegen/direct/ast-metrics.mjs` — all syntax forms, nested children,
  type-metadata exclusion, shared occurrences, recursive groups, and deep/wide
  worklists.
- `tests/codegen/cli/build-profile.mjs` — exact optimized counts across modular,
  bundle, and bundle-only modes.
- `tests/codegen/cli/rewrite-limit.mjs` — CLI validation, precedence, grouped
  arguments, cache partitioning, equivalent spellings, and low-limit failure.
- [AST metrics and rewrite-limit audit](../audit/2026-10-03/ast-rewrite-limit/report.md)
  — full-corpus comparison with diagnostics enabled.
