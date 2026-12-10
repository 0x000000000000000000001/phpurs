# Expression lowering, intrinsics, and AST traversal

`Phpurs.CodeGen` lowers PBO's TCO-analyzed `TcoExpr` trees into `PhpDecl` and
`PhpExpr` nodes. Lowering is split across four focused groups:

- **`Phpurs.CodeGen.Expr.*`**: core syntax translation (`Terms`, `Statements`,
  `Prims`, `LetRec`, `Update`, `Support`) plus allocation-eliminating
  deforestations (`MaybeDeforest`, `UnconsDeforest`).
- **`Phpurs.CodeGen.Intrinsics.*`**: direct PHP lowering for standard-library
  primitives (`Primitives`, `Uncurried`, `Strings`, `CodeUnits`, `Regex`, `Lazy`,
  `Record`, `STArray`, `STArrayEscape`, `STArrayMaybe`, `STArrayOps`, `Common`).
- **`Phpurs.CodeGen.Loops.*`**: allocation-free PHP loops for pure arrays/lists
  (`ArrayLoops.*`), pure `MonadRec` (`PureLoops.*`), `Effect`/`ST` loops and
  exception handlers (`EffectLoops.*`), and shared helpers (`Common`,
  `ScalarRecord`).
- **`Phpurs.CodeGen.{Bindings,Context,Declarations,Effects,Operators,Pipeline,Tco,TcoHelpers,Types}`**:
  TAST pass orchestration, binding-group ordering, lexical/tail/effect context,
  constructor classes, Effect-TCO, PHP operators, shared TCO helpers, and
  signature extraction.

## Expression translation contracts

`Phpurs.CodeGen.Expr.translateExpr ctx nextId expr` returns a `TranslationResult`:

- `stmts` execute strictly before `expr` is consumed.
- `nextId` is the next unused temporary/label counter; thread it through sibling
  translations so live locals never alias.
- `TranslationContext.boundVars` maps optimizer local IDs to renamed PHP locals;
  `nullableMaybeVars`, `scalarRecordVars`, and `unboxedSTArrays` track deforested
  local bindings within their lexical scope.
- `recursiveVars` marks captures that require PHP references (`&$x`) so a closure
  observes its own initialization.
- `loops` and `isTail` identify legal tail jumps. Arguments are evaluated into
  temporaries before loop slots are reassigned, preserving simultaneous updates.
  Direct parameter registers are enabled outside private-constructor modules when
  no nested TCO loop captures them; otherwise buffered `__tco_var_*` slots are
  used.
- `inEffectBlock` indicates that the expression is already inside an executing
  effect body; otherwise an effect node is wrapped in a zero-argument PHP closure.

`translateValue` resets tail/effect position for operands while keeping lexical
scope. `translateValues` lowers operand arrays left-to-right inside a single
local `ST` region so accumulation is linear in operand count plus emitted
statements (see `tests/codegen/codegen/operand-accumulator.mjs` and the
[linear-accumulator audit](../../audit/2026-10-03/linear-accumulator/report.md)).

### Memoized free variables (`Phpurs.PhpAst.FreeVars`)

`Phpurs.PhpAst.FreeVars.freeVars` shares PBO's `freeVarsWith` scope rules and
memoizes each visited immutable `TcoExpr` node (using a weak-key table on Node.js
and a pointer-keyed cache on Go). Cached values hold **original local-ID strings**
only; renaming via `boundVars` and reference capture via `recursiveVars` happen on
every use, so shared subtrees translate safely across different lexical and
effect contexts. Passes and rewrites must never mutate an analyzed `TcoExpr`.
See `tests/codegen/printer/free-vars.mjs` and the
[free-variable audit](../../audit/2026-10-03/free-vars/report.md).

## Intrinsics, loops, and deforestations

### Direct intrinsics (`Phpurs.CodeGen.Intrinsics.*`)

| Module | Scope |
| --- | --- |
| `Primitives` | Curried `Data.Ord`, `Data.Enum`, core constructors, `Data.Show`, `Data.Array.NonEmpty`, `Data.Int`, `Data.Number` (including bounded vs unbounded int32 multiply parity), plus dispatch to `Lazy`, `Record`, and `Strings`. |
| `Uncurried` | Uncurried `Record.Unsafe.Union`, `Data.Array.{unsafeIndexImpl,indexImpl}`, and uncurried `Data.Ord` implementations. |
| `CodeUnits` | Direct lowering for `Data.String.CodeUnits` operations (`length`, `charAt`, `drop`, `take`, `slice`, `countPrefix`, `singleton`, `indexOf`, `lastIndexOf`, etc.). |
| `Strings`, `Regex` | Direct lowering for `Data.String.{Common,CodePoints}` (including algebraic fusion of `Data.Array.length (Data.String.Common.split ...)`) and `Data.String.Regex`. |
| `Lazy`, `Record` | Direct lowering for `Data.Lazy` (`defer`/`force`), `Record.Unsafe`, and `Record.Builder`. |
| `STArray`, `STArrayEscape`, `STArrayMaybe`, `STArrayOps` | Direct `Data.Array.ST` operations, `EffectBind` `Maybe` deforestation (`popImpl`, `shiftImpl`, `peekImpl`), and escape-verified unboxing of local `STArray`s into plain PHP arrays. |

### Loop lowering (`Phpurs.CodeGen.Loops.*`)

- **`ArrayLoops` (`Compose`, `Eq`, `Filter`, `Fold`, `FoldFuse`, `FoldM`,
  `FoldMStep`, `FoldScalar`, `FoldSnoc`, `List`, `ListFold`, `Map`, `Nub`,
  `Sort`, `Support`, `Traverse`, `TraverseStep`, `Unfold`, `Zip`)**: fuses and
  lowers pure `Array` and `List` pipelines (`map`, `mapWithIndex`, `arrayBind`,
  `filter`, `foldl` with `\array_sum`/record scalarization/COW `snoc`, `foldr`,
  `foldM`, `traverseArrayImpl`, `unfoldrArrayImpl`, `eqArray`/`eqArrayImpl`,
  `zipWith`, `unzip`, `mapMaybe`, `any`, `all`, `sort`/`sortBy`/`sortWith`,
  `nub`/`nubBy`, `enumFromTo`, and `composeImpl`) into tight PHP loops while
  preserving sparse-array and iterator fallback semantics.
- **`PureLoops` (`State`, `Step`, `Support`)**: lowers `Control.Monad.Rec.Class`
  (`tailRec`, `Identity`/`Either`/`Maybe` `tailRecM`) into PHP `goto`/`while`
  loops, sharing `Loops.ScalarRecord` with `ArrayLoops.FoldScalar` for parallel
  scalar replacement of non-escaping loop-state records.
- **`EffectLoops` (`Iterators`, `FoldM`, `TailRec`, `TailRecMatch`, `TailRecStep`,
  `Exceptions`, `Support`)**:
  - Lowers `Effect`/`ST` loops (`forE`, `foreachE`, `whileE`, `untilE`, `ST.for`,
    `ST.foreach`, `ST.while`, `ST.run`, `unsafePerformEffect`, `foldM`,
    `traverseArrayImpl`, `Foreign.Object.ST.poke`) and `Effect`/`ST` `tailRecM`
    (inlining known or PBO-beta-reduced step bodies into zero-allocation `goto`
    loops and lowering dynamic step functions into `while ($step instanceof Loop)`
    without allocating intermediate `Ref` cells).
  - **`Exceptions`**: lowers `Effect.Exception.try` and
    `Effect.Exception.catchException` inside effect blocks directly into native
    `PhpTryCatch` (`try { ... } catch (\Throwable $err) { ... }`), avoiding
    closure wrapper allocation.

### Effect-TCO and `Maybe`/`uncons` deforestation

- **Top-level Effect-TCO (`CodeGen.Declarations.translateEffectLoopBinding`)**:
  a self-recursive top-level binding whose body is an `EffectDefer`/effect node
  with a self-tail call inside an `EffectBind` continuation is lowered into a
  single thunk containing a `tco_loop_*` `goto` loop (`effectLoop: true`), keeping
  recursive `Effect` loops constant-stack and allocation-free.
- **Local `LetRec` lowering (`CodeGen.Expr.LetRec`)**: single self-recursive local
  functions lower to inline `goto` loops (`translateTailJump` / `wrapLoopBody`);
  other recursive groups use reference-capturing PHP closures unless already
  lifted by `Phpurs.TastPass.LetRecLift`.
- **`MaybeDeforest` (`CodeGen.Expr.MaybeDeforest`)**: deforests non-escaping
  `let x = Data.Array.{index,indexImpl} ...`,
  `Data.String.CodeUnits.{charAt,indexOf,indexOf',lastIndexOf,lastIndexOf'} ...`,
  and `Data.Enum.charToEnum ...` bindings into nullable (`null`) or non-negative
  (`>= 0`) scalar PHP locals whenever `x` is inspected solely via `OpIsTag` and
  `x.value0` (eliminating `new Data_Maybe_Just(...)` allocations).
- **`UnconsDeforest` (`CodeGen.Expr.UnconsDeforest`)**: deforests
  `let x = Data.String.CodeUnits.uncons s in case x of ...` when only `head` and
  `tail` are consumed on the `Just` branch, using a single-byte ASCII fast path
  with full UTF-16 code-unit fallback for multi-byte leading bytes.
- **Closed record-update fusion (`CodeGen.Expr.Update`)**: reconstructs a fresh
  record directly when `Typed` proves a closed row where every label is updated
  once on the same root; partial updates and open rows retain clone-and-assign.

## Key lowering invariants

- **Short-circuiting:** statements produced by the right operand of `&&` or `||`
  stay inside a deferred branch, never hoisted before the operator.
- **Remaining arity:** `CodeGen.Types.remainingArity` accounts for partially
  applied arguments (including dictionaries) so forwarding wrappers and the
  printer's arity table agree.
- **Callable effect results:** `EffectFn` and `EffectBind` execute opaque actions
  once; an explicit effect body has already yielded its result (which may itself
  be an action or canceler). `Typed` and `TypeApp` preserve this distinction
  (`tests/codegen/codegen/effect-results.mjs`).

## PHP AST analysis and traversal contracts (`Phpurs.PhpAst.*`)

`Phpurs.PhpAst` defines `PhpExpr`, `PhpDecl`, `PhpParam`, `PhpFile`, and the
`nonCallableMarker` sentinel. Two shared utility modules support all PHP passes:

- **`Phpurs.PhpAst.Traversal`** provides structural operations with explicit
  scope boundaries:
  - `children` visits all direct expression children, including nested function
    bodies and global initializers; `localChildren` treats nested declarations as
    opaque.
  - `mapChildren` maps every direct expression child; callers control recursion
    and scope-sensitive rewrites.
  - `mapBranches` rewrites statement lists of `if` and `switch`; `mapBlocks` also
    traverses `while` and `try`/`catch` (`PhpTryCatch`); `mapFunctionBodies`
    rewrites function declaration bodies. Conditions, case labels, and nested
    function headers are preserved.
- **`Phpurs.PhpAst.Analysis`** provides shared CFG, liveness, variable-mention,
  call-flattening, purity, variable-substitution, fresh-name, and single-entry
  TCO-loop slicing queries consumed across `Phpurs.PhpPass.*`.

Enumeration order in `Traversal` is structural, not PHP evaluation order
(`PhpMatch` lists the default before arms; passes such as `ArrayRefs` keep
explicit arms-before-default scans). Passes own their own allowlists and budgets
(for example, `CopyCleanup.supportedChildren`).

When adding a constructor to `PhpExpr` in `Phpurs.PhpAst`:

1. Update both exhaustive matches in `Phpurs.PhpAst.Traversal`.
2. Review `Phpurs.PhpAst.Analysis` and every PHP pass's admissible forms and
   scope assumptions.
3. Add a constructor sample in `tests/codegen/printer/ast-traversal.mjs` (which
   verifies every exported `PhpExpr` constructor).

### Structured AST nodes vs `PhpRaw`

Structured AST constructors replace raw PHP strings and must not regress to
`PhpRaw`:

- `PhpDirectCall` resolves a generated module global through `$GLOBALS`;
- `PhpNamedCall` prints a literal PHP function name (builtins and `\phpurs_*`
  helpers);
- `PhpGlobalSlot` and `PhpUnset` model `$GLOBALS['...']` and `unset($x)`;
- `PhpTryCatch` models native PHP `try { ... } catch (\Throwable $e) { ... }`;
- `PhpUnaryOp` models unary operators (no `PhpRaw ""` sentinels).

The only accepted `PhpRaw` escape hatches are the contracted `ArrayCallbacks` /
`ListFusion` guards and loop templates, nullary singleton `::$instance` accesses,
and the generated pattern-match error statement.
