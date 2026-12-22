# The egress holds struct and enum values as their scalars

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · gc` ·
**Size:** L · **Status:** not started; after [285](285-scalar-aggregates.md) · **Source:** 285.1, which chose B′ (values
as scalars across calls and inside the egress) as the end state and split it into 285, 286 and 287.

## What

The egress's value map holds each struct and enum SSA value as its list of scalars, as Swift's IR generation holds a
value as an explosion. `makeStruct`, `makeEnum`, `extractField`, `enumTag` and `extractPayload` assemble and pick
scalars; `makeEnum`'s slot round trip and `extractPayload`'s and `enumTag`'s spills go away. An aggregate is built
only where LLVM needs one: a result returned, and a parameter until [286](286-scalar-parameters.md) splits
parameters.

Where an enum keeps its empty cases in a reference's spare values, `enumTag` compares the reference itself, and a
load of a reference states `!nonnull`: the half of 285's facts on scalars (*Spare values at a join*, option C) that
[285](285-scalar-aggregates.md).4's ranges leave.

## Why

After 285, SROA and InstCombine already turn the egress's other aggregate forms into scalars in optimized builds.
This task makes the IR scalar before optimization, without relying on them.

- **Debug builds**, which run only `mem2reg` and `sroa`, get scalar IR too.
- **Less IR for LLVM to clean up**: no `insertvalue` chains, slot round trips or spills. Compile time, to measure.
- **Loops over values whose spare values are in a reference.** `for x in a` over an `Array<Pair>`,
  `struct Pair { let box: Box; let n: Int }`, tests whether `box` is null; `enumTag` reads it back as an `i64`
  through a stack slot, which SROA leaves alone in the GC address space, so the slot stays in the loop and the loop
  has no trip count. Read in place and stated `!nonnull`, the test folds as 285.4's ranges fold it for a `Bool`.
- **Each word of a value is its own SSA value**, the substrate [179](179-value-level-gc-classification.md) needs to
  root a conditional word in a register; today a frame home holds it.

## Design questions

1. **The representation.** A value as its scalars in layout order, the index paths `LLVMGenLayout.swift`'s types
   give, and how an enum's layouts (tag only, over extra inhabitants, tagged, spare bits) read and write words.
2. **Boundaries.** Results, calls (before and after 286), stores, the erased paths (a composed value held by
   buffer), the actor and fiber environments.
3. **Shaped homes.** A homed value stored and read word by word; `loadReloading` already reads conditional words one
   at a time, volatile.
4. **`!nonnull`'s rule.** It holds where no field or element typed as a reference ever holds null: the collector,
   moves and lending (276), zeroed memory read before it is written. 285.4's rules for which loads state facts carry
   over.
5. **Helpers that read a value's words**: `strLen`, `strPtr`, the builtins (`EgressBuiltins.swift`,
   `EgressArithmetic.swift`), `LLVMGenRuntime.swift`.

## Work

- **287.1** Design, with a survey of every site that reads or builds a struct or enum value, and a baseline: compile
  time (release and debug), IR size before optimization, debug-build speed of the kernels.
- Further phases follow the design.
- **Acceptance:** the `Array<Pair>` loop above vectorizes; no kernel or benchmark slower; compile time measured against the baseline; the full suite, its
  GC-stress and moving-collector legs included, green.

## Dependencies & relationships

- **After** [285](285-scalar-aggregates.md). **Independent of** [286](286-scalar-parameters.md); with both done, an
  aggregate remains only where a result is returned.
- **Touches** [176](176-shaped-gc-roots.md) (shaped homes), [178](178-runtime-gc-performance.md).2 (volatile shaped
  loads), [179](179-value-level-gc-classification.md) (conditional words in registers).

## Refs

Swift IRGen's `Explosion` (`lib/IRGen/Explosion.h`); Go's SSA `decompose` pass; LLVM, *Performance Tips for Frontend
Authors* (aggregate values).
