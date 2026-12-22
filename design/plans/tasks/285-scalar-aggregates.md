# Struct and enum values as scalars in the egress's LLVM IR

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · gc` ·
**Size:** S–M · **Status:** 285.1 done (design: B′ as the end state; this task block parameters, then loads and
stores field by field; [286](286-scalar-parameters.md) and [287](287-egress-value-explosion.md) the rest); 285.2 done
(block parameters as scalars); 285.3 done (loads and stores field by field); 285.4 done (range facts on loads); 285.5 done (measured). **Done** ·
**Source:** [117](117-loop-improvements.md).4.2: an array `for` loop is 7× its
`while` because LLVM cannot see through an `Option` held as one aggregate value.

## What

The egress writes a struct or enum SSA value as one LLVM first-class aggregate (`insertvalue`/`extractvalue` over a
struct type), and a block parameter of such a type as one phi of that aggregate. LLVM optimizes aggregate SSA values
poorly: its guide for frontend authors (Performance Tips) says to avoid them and to load and store fields instead.
Clang keeps aggregates in memory for SROA to split; rustc keeps a two-field value as a pair of scalars ("scalar
pair") and larger ones in memory. This task makes the egress hand LLVM struct and enum values as scalars, so LLVM's
jump threading, GVN, LICM and vectorizer work on them as on any integer or pointer.

## The measured case

`for x in a { s = s + x }` lowers to a `switch` on `it.next()` (`ForLoops.swift`). Once `ArrayIterator.next` is inlined,
its two returns meet in a block parameter, so the loop tests the tag of a phi of `Option<Int>`'s aggregate with a
constant `none` coming in:

```
%arg2 = phi %"enum.…Option<Int>" [ %some, %bb12 ], [ { i64 0, i64 1 }, %bb3 ]
%tag  = extractvalue %"enum.…Option<Int>" %arg2, 1
```

LLVM's jump threading and InstCombine look through phis of scalars, so the `none` path never goes straight to the exit,
the loop has no trip count, and it does not vectorize: summing a 1,000,000-element array 200 times takes 101 ms as
`for x in a` and 14 ms as a `while` over the index, polls or not (117.3's kernels: `sum` 103.1 against 14.7 ms, `count`
103.4 against 14.6). With the tag a scalar phi, LLVM threads it itself.

## Where else it applies

Any struct or enum value that meets at a join: an inlined function with several returns of a struct or enum type
(the `Inline` pass joins them in a block parameter of the return type; every iterator's `next()`, `Option` and
`Result` helpers); a struct carried around a loop (`var p: Point`, a `String` built up); an `if` or `switch` assigning
one; `Result`-based error handling. 148.1 already defers scalar promotion of by-value struct and enum fields on an
aggregate phi across a safepoint (I10).

## Design (285.1)

### Measured first

A prototype split block parameters only (option A under *Scope*). Release, one carrier, medians:

| | before | block parameters split | and 117.4.4's barrier fix |
|---|---|---|---|
| micro-test `while` | 15 ms | 16 | 16 |
| micro-test `for i in 0..<a.count` | 107 | 16 | 16 |
| micro-test `for x in a` | 108 | 85 | 16 |
| kernel `sum` | 112 | 83 | 16 |
| kernel `count` | 113 | 76 | 16 |
| kernel `matmul` | 62 | 40 | 40 |
| kernel `sieve` | 68 | 65 | 65 |
| `probe`, `insertion`, `bytes`, `spectral` | | unchanged | unchanged |

Checksums match, and with both prototypes the full suite passes (4,410 cases). The range loop's `RangeIterator.next` returns `Option<Int>` through the same join, which is where
117.4.1's conditional step came from. Split, the standalone `arraySum` vectorizes; the copy inlined into `main`
stays at 85 ms for a cause in SSAIR ([117](117-loop-improvements.md).4.4): once `ArrayIterator.next` is inlined,
its store to `self.index` keeps a `writeBarrier` whose object is the iterator's `stackAlloc` slot. The egress lowers
that barrier as a plain store (`storeField` on a frame address), but `recordedSlots` counts the barrier as a use
that lets the slot's address escape, so the slot is recorded, its address goes into each poll's `deopt` bundle, and
LLVM keeps the iterator in memory, reloading the array's count every iteration.

### Scope

The ways to hand LLVM scalars:

- **A. Block parameters.** A struct or enum block parameter becomes one phi per scalar of its LLVM type, nested
  structs and arrays flattened. After a block's phis the egress rebuilds the aggregate with `insertvalue`, and every
  use reads that; each incoming edge passes its argument's scalars, extracted at the end of the predecessor.
  InstCombine folds an `extractvalue` of the rebuilt value to its phi. The change is local to `defineFunction`'s
  block setup, `passArgs` and `flushIncomings`.
- **B. Every struct and enum value as scalars.** The egress keeps each struct and enum SSA value as its scalars and
  builds an aggregate only where LLVM needs one. `makeEnum`'s slot round trip and `extractPayload`'s spill become
  picks of a scalar. Swift's IR generation holds a value this way, as an *explosion*: a list of LLVM scalars. After
  SROA and InstCombine, LLVM sees the same as with A except at phis, because those passes already reduce the slot
  round trips and `extractvalue` of an `insertvalue` chain to scalars. The change runs through all of the egress's
  value plumbing.
- **B′. B, and parameters as scalars.** A struct or enum parameter becomes one parameter per scalar up to a register
  budget, and goes by address above it. Swift's native calling convention passes an explosion this way; Go's register
  ABI passes a struct's fields in separate registers when they all fit; rustc passes a value of up to two scalars as
  two arguments. The machine code for an argument stays the same, since SelectionDAG already gives each element of an
  aggregate argument its own register. What changes is what LLVM knows about a call it leaves out of line:
  `captures(none)`, `readonly`, `noalias`, `nonnull` and `memory(argmem: …)` apply to pointer parameters only, so a
  reference inside an aggregate parameter gets none of them, and dead-argument elimination removes a parameter whole
  or keeps it whole. Split, the egress can also state facts per scalar (`range` on a tag, `nonnull` on a reference).
  The change reaches every signature and every call.
- **C. Values in memory, split by SROA** (Clang's way). Under statepoints a reference left in an alloca SROA does not
  promote is a root the rewrite cannot see, and a value with conditional content is recorded by address, which
  keeps its alloca from SROA. Both conflict with the collector.

Results stay aggregates under every option: an aggregate is LLVM's only multi-value return.

Loads and stores of struct values are a separate step. InstCombine splits an aggregate load or store into its fields
only when the struct has no padding, so a struct with a `Bool` field (a byte beside words) loaded from an array
element or an object field stays one aggregate load, which the loop vectorizer rejects and GVN and LICM treat as one
value. Emitted field by field, every layout reaches LLVM as scalars.

**Chosen: B′ as the end state, reached in steps, each measured.** A comes first, and stays: under B a block
parameter is one phi per scalar anyway. The steps, split by size:

- **285** (this task): A, then loads and stores field by field. Together they keep values scalar inside a function.
- **[286](286-scalar-parameters.md)**: parameters as scalars, with the register budget (B′'s calling convention).
- **[287](287-egress-value-explosion.md)**: the egress holding every struct and enum value as its scalars (B's
  representation).

A call can extract a value's scalars and a function can rebuild an aggregate from its scalar parameters, both folded
by InstCombine, so 286 needs nothing of 287.

LLVM also makes aggregate phis of its own: SimplifyCFG merges a function's returns into one block (`common.ret`),
and the inliner joins a callee's returns, each as a phi of the return type. After the prototype, `loop_kernels` and
`frames_strings` keep one each, in an out-of-line `next()` (before: 30 and 7 in the egress's IR); `speed_nomu`,
`binary_tree`, `micro_carried` and `frames_mutating` have none. A pass splitting aggregate phis at the peephole
extension point, where `DropInlinedStackChecksPass` runs, would cover them. Set aside until a measurement shows one
costs time.

### Conditional content

Rooting is unchanged. A split parameter's scalars are its LLVM type's elements, so an enum payload word typed `i64`
([260](260-enum-layout.md)) and `String`'s words become `i64` phis. A value with conditional content that crosses a
safepoint or is live at a loop header is homed as before ([176](176-shaped-gc-roots.md)): the egress stores the
rebuilt value into its home at block entry, and every read goes through `val` to the home, its conditional words
loaded volatile. The phis feed only that store, so no copy of a conditional word in a register is read past a
safepoint. [178](178-runtime-gc-performance.md).2's narrowing of the volatile loads is unaffected.

### References and the statepoint rewrite

A reference in a split parameter is a `ptr addrspace(1)` phi, which `rewrite-statepoints-for-gc` relocates
directly. `nomu-split-reference-aggregates` stays: parameters, call results, loads and LLVM's own aggregates (the
phis above, an `extractvalue` sunk past a call) still hold references inside aggregates. I10 stays an SSAIR rule.
What changes is that a struct block parameter no longer reaches LLVM as an aggregate phi, the hazard
[148](148-ssair-optimizer-tier.md).1 cites for leaving by-value struct and enum fields out of scalar promotion.
Widening scalar promotion stays 148's.

### Large values

`nomu-indirect-large-values` rewrites signatures, which this leaves alone. A large block parameter becomes as many
phis as it has scalars. SelectionDAG already splits an aggregate phi into one virtual register per element, so
register allocation sees the same values. No limit, unless compile time or frame size later calls for one.

### Debug info

The egress emits line locations and no variable info (`declareLocal` has no callers), so nothing describes a block
parameter. When variables get debug info, a split value is described piece by piece with `DW_OP_LLVM_fragment`, as
SROA describes the pieces it makes.

## Spare values at a join

After 285.3, a loop over an array of `struct Flagged { let n: Int; let flag: Bool }` still has no trip count.
`ArrayIterator.next`'s two returns meet at a join and the loop tests the case. `Option<Flagged>` keeps `.none` in
`Flagged`'s spare values (extra inhabitants), so the test is whether the `flag` byte is 2. On the `.none` edge the
byte is a constant and LLVM folds the test; on the `.some` edge it comes from the element load, about which LLVM
knows nothing. Where the spare values are in a reference (`struct Pair { let box: Box; let n: Int }`, `.none` a null
`box`), `enumTag` reads the case through a stack slot, the reference read back as an `i64`; SROA leaves that
reinterpretation in the GC address space alone, so the slot stays in the loop.

The fixes weighed:

- **A. Range facts on integer scalars.** A load states, for each integer scalar, the values its type can hold there
  (`!range`), as rustc does on its bool and tag loads. Covers spare values in a `Bool`, an enum's tag and `String`'s
  tag word, and every other test of such a loaded value. A wrong fact is undefined behavior.
- **B. Known-constructor threading in SSAIR.** When a block receives an enum a predecessor built with `makeEnum` and
  tests its case at once, that predecessor branches straight to the matching case (Swift SIL's `switch_enum` jump
  threading, GHC's case-of-known-constructor). Covers every payload type, for values built and matched in one
  function after inlining.
- **C. Spare values in references.** `enumTag` compares the reference itself, and reference loads state `!nonnull`.

**Chosen: facts on scalars, A and C, as the long-term fix.** They tell LLVM what each scalar can hold wherever it
comes from: a load (metadata), and a parameter once [286](286-scalar-parameters.md) splits parameters (`range` and
`nonnull` attributes). A test against a spare value then folds wherever LLVM can prove the case, at a join or
elsewhere; rustc's loops over slices of `Option` vectorize this way. A is 285.4. C comes with
[287](287-egress-value-explosion.md), whose `enumTag` reads the scalars directly; what it adds is `!nonnull` on
reference loads. B is redundant for loops once A and C are in. Its lasting value is to escape analysis, which counts
a `makeEnum` operand as escaping, so an object returned in an `Option` and matched at once stays on the heap. It
stays in [148](148-ssair-optimizer-tier.md) on those grounds, beside 148.1's precise escape query, which reaches the
same by relaxing aggregate containment.

Measured by hand on 285.3's case, LLVM's O3 pipeline over the egress's IR: with `!range !{i8 0, i8 2}` on the `Bool`
loads, the test against 2 folds, the loop's only exit is its count, and with the poll strip-mined it vectorizes;
without the range it does not. `struct Tagged { let n: Int; let k: Kind }`, `Kind` an enum of three cases, tests its
tag byte against 3 the same way.

### Range facts (285.4)

- Each integer scalar of a loaded value gets an exclusive upper bound from the loaded type: a `Bool` byte 2; a
  tag-only or tagged enum's tag its case count; `String`'s tag word `3 << 60` (its top nibble 0 to 2). A scalar that
  holds a type's spare values is bounded by the first of them, `first << shift`.
- An enum over its payload's spare values raises the bound at that scalar by the cases it puts there: in an
  `Option<Flagged>`, the `flag` byte is below 3; in an `Option<Option<Flagged>>`, below 4.
- A tagged enum's payload words, where cases overlap, and references get no range.
- Writing an empty case zeroes the whole value first, so every range holds 0; each above does.
- Only loads of memory that holds a value of the loaded type state ranges: fields, elements, frame homes and slots,
  globals, actor messages, witnesses. Loads through `Ptr` and `RawPtr` read memory Nomu may not have written, and
  state none.
- The bounds come from `ShapeEnv`, beside `extraInhabitants`, so spare values and ranges follow one rule.

## Work

- **285.1** Design. **Done** (above): B′ as the end state; this task does block parameters and loads and stores field
  by field, 286 and 287 the rest; rooting of conditional content unchanged; `nomu-split-reference-aggregates` and I10
  stay.
- **285.2** Block parameters as scalars. **Done.** `defineFunction` gives a struct or enum block parameter a phi per
  scalar of its LLVM type (`scalarTypes`) and rebuilds its value after the block's phis (`assemble`); `passArgs` and
  `flushIncomings` take one `val` per edge argument and pass its scalars (`scalars(of:)`) from the end of the
  predecessor. A reference phi is marked `is_base_value`, as an array phi is, so the statepoint rewrite adds no second
  base phi and the collector's uniqueness count sees one root; the exception is a spare-bits enum's reference that
  carries the case, a derived pointer (`LLVMGen.spareBitCaseElements`).
  - Suite case `value-refs/joins` (`tests/fixtures/value_ref_matrix/joins`), across every pipeline and collector leg:
    a struct holding a reference, an `Option` of a reference, a spare-bits enum and an `Option<String>`, each joined
    from an inlined function's two returns and read after collections. The existing cases hold such values outside
    any join.
  - Full suite 4,460 cases green; unit tests green but `//src/planner:planner_tests`, which failed before.
  - No aggregate phi left in the egress's IR. Micro-test: range loop 107 → 15 ms, the `while`'s; `for x in a` 108 →
    82 (the rest is 117.4.4). Kernels against the build before: `matmul` 60 → 39 ms, `sum` 110 → 82, `count` 111 →
    75, `sieve` 67 → 64, `insertion` 34 → 32, `probe`, `bytes` and `spectral` unchanged; checksums identical.
- **285.3** Loads and stores field by field. **Done.** `LLVMGen.loadValue` and `storeValue` load and store a value
  one scalar at a time and hand each instruction to a callback, so a site's attributes land on every scalar: TBAA on
  array elements (`storeField` takes the callback too), volatile on conditional words (`loadReloading` builds on
  `loadValue`, which replaces `loadLeafWords`, `wordPath` and `insertWord`), invariance on globals. Every load or store
  of a struct or enum value into heap memory, a frame slot the collector records, a slot passed to a call or a raw
  pointer goes through them: SSAIR `load` and `store`, `storeField`, the shaped homes and recorded slots, globals,
  actor message arguments, witness thunks, channels and `select`, `Ptr` and `RawPtr`, adapters and erased calls.
  `makeEnum`'s slot and the spills in `extractPayload` and `enumTag` stay; SROA removes them, and 287 replaces them.
  - Measured case: a loop summing a field of an `Array<Flagged>`, `struct Flagged { let n: Int; let flag: Bool }`.
    Before, the element load stayed one `load %struct.Flagged` (InstCombine leaves a padded struct whole) and the
    loop did not vectorize, where the same loop over an unpadded struct does. After, the optimized IR holds no
    aggregate load or store, in this case or in any benchmark. The loop still does not vectorize: its exit tests the
    loaded `Bool` byte against 2, the extra inhabitant `Option<Flagged>` uses for `.none`, which LLVM cannot rule out
    without a range fact on the load (*Spare values at a join*, 285.4).
  - Full suite 4,460 cases green; unit tests green but `//src/planner:planner_tests`; kernels and the micro-test as
    after 285.2.
- **285.4** Range facts on loads (*Range facts*). **Done.** `ShapeEnv.scalarBounds` gives a type's bounded integers
  by byte offset (`ScalarBound`), beside `extraInhabitants`. `loadValue(of:)` states them as `!range` on the loads of
  a value of a known type: SSAIR `load` and the frame homes (`loadReloading`), globals, a closure's arguments read
  by address, witness results and conformers, actor message arguments. `Ptr`, `RawPtr`, channel and `select` loads
  state none. A `Bool` loaded on its own is an `i1`, which LLVM already reads as 0 or 1.
  - Unit test `ShapeTests.testScalarBounds`: every layout, nested `Option`s, `String`, a byte tag using all 256
    values, and an enum over `String` whose empty cases use every value of the tag word.
  - Suite case `enum-layouts/bounds` (`tests/fixtures/enum_layout_matrix/bounds`), across every pipeline and
    collector leg: values at the top of each bound in array elements and class fields, read back through `for`
    loops. With the widening for enums over spare values taken out, its release legs report `bad 690`.
  - 285.3's loop and `Tagged`'s vectorize. Summing an `Array<Flagged>` of 1,000,000 elements 200 times: 81 → 72 ms,
    the unpadded struct's time; with an `if x.flag`, 93 → 80. The `Array<Pair>` loop, its spare values in a
    reference, still does not vectorize (287).
  - Full suite 4,510 cases green; unit tests green but `//src/planner:planner_tests`; kernels as after 285.3.
- **285.5** Measure. **Done.** Against the build before 285.2 (snapshots `before-285` and `after-285.4`): release,
  one carrier, medians of 11 interleaved runs, every program's output the same under both.

  | | before | after |
  |---|---|---|
  | micro-test `while` | 15 ms | 15 |
  | micro-test `for i in 0..<a.count` | 109 | 15 |
  | micro-test `for x in a` | 110 | 82 |
  | 285.3's case, `Array<Flagged>` | 112 | 72 |
  | the same with `if x.flag` | 114 | 81 |
  | `Array<Tagged>` (an enum field) | 111 | 72 |
  | `Array<Plain>` (two `Int`s) | 110 | 72 |
  | kernel `sieve` | 67.0 | 63.1 |
  | kernel `matmul` | 60.6 | 39.2 |
  | kernel `sum` | 110.5 | 82.3 |
  | kernel `count` | 110.9 | 74.6 |
  | kernel `insertion` | 33.8 | 32.2 |
  | kernel `spectral` | 3.4 | 3.1 |
  | kernels `probe`, `bytes` | 8.2, 48.9 | 8.1, 49.2 |

  `frames_tree`, `frames_strings`, `frames_loops`, `frames_fib`, `frames_mutating`, `binary_tree`,
  `micro_dispatch`, `mem_routines` and `alloc_live` are within 2% in wall time. None of these programs has an
  aggregate phi in the egress's IR or an aggregate load or store after optimization. LLVM's own aggregate phis
  remain where it merges an out-of-line `next()`'s returns (`common.ret`): one in `loop_kernels`, one in
  `frames_strings` (a `String`), as 285.1 found. The rest of `for x in a`'s gap is 117.4.4's.
- **Acceptance:** no aggregate phi in the egress's IR, and no aggregate load or store; the micro-test's range loop at
  its `while`'s speed; `sum`, `count` and `matmul` faster and no kernel slower; 285.3's case vectorizes; the full suite,
  its GC-stress and moving-collector legs included, green. `for x in a` at its `while`'s speed is 117.4's, with
  117.4.4.

## Dependencies & relationships

- **Unblocks** [117](117-loop-improvements.md).4.2, and with the prototype closes the gap 117.4.1 describes.
- **Alongside** 117.4.4 (the barrier on an inlined receiver's slot), which the array loop also needs.
- **Followed by** [286](286-scalar-parameters.md) (parameters as scalars, with 285.4's ranges as attributes) and
  [287](287-egress-value-explosion.md) (the egress's representation, and `!nonnull` on references), which complete B′
  and the facts on scalars.
- **Leaves** known-constructor threading to [148](148-ssair-optimizer-tier.md), for escape analysis.
- **Touches** [176](176-shaped-gc-roots.md) (shaped values), [260](260-enum-layout.md) (payload words),
  [178](178-runtime-gc-performance.md).2 (volatile shaped loads), [148](148-ssair-optimizer-tier.md).1 (I10, scalar
  promotion of by-value fields).

## Refs

LLVM, *Performance Tips for Frontend Authors* (aggregate values); rustc's `ScalarPair` layout; Clang's aggregate
lowering through memory and SROA; Swift IRGen's `Explosion` and native calling convention; Go's register ABI and
SSA `decompose` pass; Swift SIL's `switch_enum` jump threading; LLVM LangRef, `!range` and `!nonnull` metadata;
rustc's scalar valid ranges (`WrappingRange`) and the load metadata it emits from them.
