# Printing and shared runtime contracts

`Phpurs.Printer` renders a lowered, optimized `PhpFile` into PHP 8.4+ source code
for modular or single-file bundle output.

## Printer module layout

| Module | Responsibility |
| --- | --- |
| `Phpurs.Printer` | Public facade (`printPhpFile`, `printExpr`, `genCurry`, `safeName`, `safeFuncName`). |
| `Phpurs.Printer.Context` | `PrinterContext` carrying accumulated `arities` and known `exacts` sets (`exactSuffix = "__phpurs_exact"`). |
| `Phpurs.Printer.Names` | Qualified global identifiers, native PHP function names, and demand-checked foreign reads (`printGlobal`). |
| `Phpurs.Printer.Support` | Non-callable return proofs (`allReturnsNonCallable`, `isNonCallablePhpType`), call flattening/resolution (`printCall`), capture deduplication (`printCaptures`), switch extraction, and `continue` depth resolution. |
| `Phpurs.Printer.Expr` | Expression and statement rendering, native call selection, and `genNativeCurry` / `genCurry` entry points. |
| `Phpurs.Printer.Curry` | Curried PHP closures (`genCurryWith`), small binary closure specialization, fast partial-application checks, and return convergence (`printCurryStatements`). |
| `Phpurs.Printer.Decl` | Declaration printing (`PhpNativeFunction`, `PhpUncurriedFunction`, `PhpPrivateFunction`, `PhpCompactLoop`, `PhpGlobalAssign`), `stripObjectOnlyByRef`, selective runtime requires, and file envelopes. |
| `Phpurs.Printer.DeclExact` | Exact-arity body discovery (`exactBodies`), `__phpurs_exact` function emission (`genExactFunction`), and fast currying wrappers (`genExactWrapper`). |
| `Phpurs.Printer.EntryPoint` | Modular (`printModularEntryPoint`) and bundle (`printBundleEntryPoint`) startup scripts (Composer autoload, exception handler, `main`, Revolt event loop). |
| `Phpurs.Printer.Runtime` | Shared global runtime (`sharedRuntime`, `sharedRuntimeFile`, `bundleHeader`), generic `Phpurs_Data0..12` classes, curry fallback, effect/ref/value/record/promise helpers, and `phpurs_adapt_fn`. |
| `Phpurs.Printer.RuntimeFfi` | Idiomatic FFI helpers appended to the shared runtime (`PhpursExport` attribute, `PhpursCancelToken` + `toAmp()`, `phpurs_aff*`, `phpurs_effect`, `phpurs_spawn`, and `Maybe`/`Either` constructors). |

## First-class callables and exact-arity wrappers

### First-class callables (`fn(...)`)

Global exports and curry fallbacks use PHP 8.1+ first-class callable syntax
(`safeFuncName(...)`) rather than string callables or extra closure wrappers:

- Public native, uncurried, and compact-loop functions register themselves via
  `$GLOBALS['Mod_fn'] = Mod_fn(...);` (or `Mod_fn__phpurs_exact(...)` for unary
  non-callable exact functions).
- Under-application hands `Mod_fn(...)` directly to `\phpurs_curry_fallback`.

### Exact-arity bodies (`__phpurs_exact`)

`DeclExact.exactBodies` enables a private `name__phpurs_exact` body for every
positive-arity `PhpNativeFunction` that has:

1. no `&` by-reference parameter,
2. a matching positive arity entry in `allArities`, and
3. no name collision with another declared function in the module.

Cross-module positive arities in `allArities` also expose their defining module's
`__phpurs_exact` bodies (including FFI wrappers). At call sites:

- `Support.printCall` flattens nested calls and resolves saturated calls to
  `name__phpurs_exact(...)` directly (splitting any excess over-application
  arguments into `($res)(...$rest)`), bypassing the public currying wrapper.
- Direct-exact functions (`PhpUncurriedFunction` and closure-free
  `PhpPrivateFunction`, encoded via `directExactArityOffset`) are called at their
  bare function name without a `__phpurs_exact` suffix.
- Public wrappers (`genExactWrapper`) emit inline fast-path partial-application
  closures for `n - 1` arguments (and `n - 2` arguments when `n` is 3 or 4)
  before falling back to `\phpurs_curry_fallback`.
- For arity-1 exact functions proven non-callable without nested closures,
  `$GLOBALS[id]` binds directly to `name__phpurs_exact(...)`.

### Non-callable return optimization (`!noncallable`)

`Phpurs.CodeGen.Types` attaches the internal return-type marker `!noncallable`
when `ExprType` proves the result can never be a PureScript function or closure
(scalars, `Unit`, `Array`, `Record`, and core `data` ADTs). Combined with
`Printer.Support.allReturnsNonCallable` (a fixpoint check over PHP return
statements):

- `!noncallable` omits a PHP return-type declaration at the signature boundary
  (`exactReturnType` and `printReturnType` both return `""`).
- When a function or closure has no nested closures and is proven non-callable,
  `DeclExact` and `Curry` omit the runtime over-application branch
  (`$__num > N ? $__res(...array_slice(func_get_args(), N)) : $__res`) and emit
  direct `return` statements instead of `$__res = ...; goto __end;`.

### Object-only reference elision (`stripObjectOnlyByRef`)

Before printing declarations, `Printer.Decl.stripObjectOnlyByRef` drops `&` from
`PhpPrivateFunction` parameters when no function in the module mutates an array
element or reassigns a `&` parameter. PHP objects are already passed by handle,
so this avoids per-call `IS_REFERENCE` boxing while keeping in-place property
mutations identical.

## Currying and captures

- `Curry.genCurryWith` renders closures: 0-arg thunks emit plain `function()`,
  1-arg closures emit direct `function($a)`, small non-loop 2-arg closures inline
  their 1-arg partial closure, and larger multi-arg closures pair an inner
  `$__impl` with fast partial-application checks and `\phpurs_curry_fallback`.
- `Support.printCaptures` deduplicates closure `use (...)` lists per base name,
  preferring `&$x` when both a reference capture and a value capture appear.
- `Curry.printCurryStatements` rewrites `return` statements inside the current
  function scope only, leaving nested closure returns untouched.

## Selective runtime preamble and `runtime.php`

`Printer.Runtime.sharedRuntime` (combining `Runtime` and `RuntimeFfi`) is emitted
once per application:

- **Modular mode:** written once to `<outputDir>/runtime.php`
  (`sharedRuntimeFile`) and owned by the output manifest. Each module emits a
  guarded `require_once __DIR__ . '/../runtime.php'` **only** when
  `usesRuntimeHelpers` detects references to `phpurs_*`, `PhpursCancelToken`,
  `PhpursThenable`, or `PhpursExport` in its assembled FFI or body.
- **Bundle mode:** `bundleHeader` embeds `sharedRuntime` once in a leading global
  `namespace { ... }` block before all module namespaces.
- **Per-module conditional blocks:**
  - `Runtime.dataClasses` (`Phpurs_Data0`..`Phpurs_Data12`) is emitted inside a
    module namespace only when `Phpurs_Data` appears in its body.
  - `interface Phpurs_InternalCallable {}` is emitted only when the module
    contains a `PhpCompactLoop`.
  - Idiomatic FFI files with `use` imports or namespace preambles are split via
    `RuntimeNames.ffiPreambleMarker` / `ffiBodyMarker` so the preamble is placed
    before the module's `namespace` block.
- All generated calls to global runtime helpers are fully qualified (`\phpurs_*`).
  The curry fallback specializes 1–4 missing arguments with fixed PHP parameters
  and uses a variadic fallback for larger arities.
