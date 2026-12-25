# Fresh allocations LLVM can identify (`noalias`)

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · gc` ·
**Size:** M · **Status:** not started · **Source:** [286](286-scalar-parameters.md).1, which found that LLVM's alias
analysis identifies no managed object.

## What

A new object's address reaches LLVM as an identified object, as `malloc`'s result is: the allocation's result is
`noalias`. Today the inlined allocation path (`__nomu_gc_alloc`, `emitAllocHitPath`) computes the address from the
carrier's cursor, so alias analysis treats it as any pointer. A frame-promoted object reaches its uses through
`adoptManaged`'s `asm`, which hides its `alloca` the same way.

## Why

- **Inside a function**, stores into a new object's fields stop clobbering loads from other objects, and loads of
  the new object's fields forward from its initializing stores across stores to other objects.
- **Across calls**, a new object passed to a call as a `readonly captures(none)` argument stays uncaptured, so the
  caller keeps its fields in registers across the call. This is the fact [286](286-scalar-parameters.md)'s split
  gives a reference inside a struct; 286.1 found nothing reads it while no object is identified.

## Design questions

1. **The form.** A marker on the allocation's result, returning its argument with a `noalias` result (as
   `nomu.frame.addr` marks a frame address) and removed after optimization; or the allocation kept out of line
   through optimization with `noalias` and `allockind` attributes, and inlined after.
2. **What `noalias` claims**, against what the runtime does: the zeroed memory and the header the allocator writes,
   the barriers and the remembered set, the slow path, a moving collection (after the statepoint rewrite).
3. **Frame-promoted objects**: whether LLVM can see their `alloca`, against the frame tracking the `asm` serves.
4. **Each allocation site**: objects, value boxes, closure environments, array and managed buffers, actors,
   strings' heap buffers.
5. **Measure.**

## Work

- **291.1** Design, with a measured case first: a function that builds an object and reads other objects around its
  stores; and `benchmarks/scalar_params`' write kernel with its object allocated in the caller.
- Further phases follow the design.
- **Acceptance:** 291.1's case faster; no kernel or benchmark slower; the full suite green, its GC-stress and
  moving-collector legs included.

## Dependencies & relationships

- **After** [290](290-local-linkage.md) in order (no dependency on it). **Before** [286](286-scalar-parameters.md).
- **Touches** `LLVMGenRuntime.swift` (the allocation path, `adoptManaged`), the frame-address tracking
  (`TrackFrameAddresses.cpp`), [148](148-ssair-optimizer-tier.md) (escape analysis and stack promotion).

## Refs

LLVM LangRef, `noalias` and `allockind`; LLVM's `BasicAA` (identified objects, `getModRefInfo` of a call) and
capture tracking.
