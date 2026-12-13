---
name: Pass bug
about: A local optimization proves too much, refuses a valid case, or changes output
labels: bug, passes
---

## Pass

<!-- TAST passes: PartialBindings, CountedEndoFusion, ThunkFusion, StateFusion,
     ListFusion, CallbackSpecialization, ArrayCallbacks, EnumRegions,
     GenericDeforest, Simplify, StaticSpec, LetRecLift.
     PHP AST passes: CompactLoops, TailInline, NullableConstructors,
     CopyCleanup, ArrayRefs, StArrayHoist, EffectDirect, TcoRecordOpt,
     HoistCafs, StringCursor, OrdSpec, ReturnUnbox, BranchClean, RegexCursor,
     PropPromote, ScalarInduction. -->

## Input

<!-- Minimal TAST or PHP AST fixture, or the application module/function. -->

## Expected vs actual

<!-- The generated PHP (or the refusal) and what should happen. -->

## Checks

- [ ] Reproduced from a fixture in `tests/codegen/{tast,codegen,phppass,printer}/` (or can be reduced to one).
- [ ] The pass card in `docs/compiler/passes.md` matches the observed behavior.
- [ ] Budgets were not changed to hide the symptom.
