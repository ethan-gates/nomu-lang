# The egress holds struct and enum values as their scalars

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · gc` ·
**Size:** L · **Status:** 287.1 done (survey, baseline, design; decided: in steps, payloads packed in
registers); 287.2 done (struct values, loads, stores, block parameters and homes as scalars); 287.3 done (enum
values as scalars by layout, no slot); 287.4 done (`!nonnull` on references); 287.5 done (the helpers read
scalars); 287.6 done (measured against the baseline). **Done** ·
**Source:** 285.1, which chose B′ (values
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
  (Known-constructor threading, 117.4.3, has since removed the test: 287.4.)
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

## Survey (287.1)

Where the egress builds or reads a struct or enum value today (`src/llvmgen`; `SSAIRToLLVM.swift` unless named):

- **The value operations.** `makeStruct` (2124) is an `insertvalue` chain, and a single-field shaped wrapper is its
  field. `extractField` (1828) is an `extractvalue`. `makeEnum` (2165), `enumTag` (2262) and `extractPayload`
  (2304) by layout:

  | layout | `makeEnum` | `enumTag` | `extractPayload` |
  |---|---|---|---|
  | tag only | a constant | `extractvalue` | none |
  | over extra inhabitants | the payload case: `insertvalue`s; an empty case: a slot, zeroed, its extra inhabitant stored | a slot: the value stored, the extra-inhabitant field loaded as an integer | `extractvalue` |
  | tagged | the empty cases: a constant tag; a payload case: a slot, zeroed, the fields stored through the case's struct type, the tag stored | `extractvalue` of the tag | a slot: the value stored, the field loaded through the case's struct type |
  | spare bits | a payload case: a slot as tagged, then the case added to the reference; an empty case: `c << 3` | `extractvalue` of the reference, `ptrtoint` | the reference: `extractvalue`, untagged; another field: a slot as tagged |

  A slot is how today's code reinterprets bytes: a field narrower than a word shares a word with others, and a
  reference sits in an `i64` word where not every case holds one there.
- **Joins.** A block parameter is one phi per scalar (285.2); the egress rebuilds the aggregate after the phis
  (`assemble`, 1997) and every use reads that.
- **Memory.** `LLVMGen.loadValue` and `storeValue` (`LLVMGenLayout.swift`) load and store one scalar at a time, and
  rebuild or take apart the aggregate around them (285.3): SSAIR `load` and `store`, `storeField`, homes and recorded
  slots (`loadReloading`, 618; `storeHomeIfShaped`, 607), globals (`readGlobal`, 915; `defineInit`, 882), actor
  messages (`LLVMGenActor.swift`), witness thunks (`LLVMGenWitness.swift`), channels and `select`
  (`storeOptionCase`, 2916), `Ptr` and `RawPtr`.
- **Calls and returns.** Arguments and results are aggregates: direct, indirect and closure calls (`lowerCall`,
  2391), `ret` (1908) and a lifted body's result by address (`sret`), witness thunks and value witnesses, entry
  adapters, actor messages, fiber entry. The erased ABI holds a composed value by buffer and is unchanged.
- **Helpers that read a value's words.** `strLen` and `strPtr` (2506, 2524), string literals and `StringBase`
  builders (`LLVMGenRuntime.swift` 436–446, `EgressBuiltins.swift` 215, 2974), copy-on-write marking
  (`markBuffers`, 1576), a struct value receiver's field (3866), the arithmetic builtins' overflow pairs
  (`EgressArithmetic.swift`, LLVM's own `{ iN, i1 }`).
- **The value map.** `values: [Int: LLVMValueRef]` (34): 255 reads through `val` (594), which also reloads a homed
  value from its home, and 37 `define`s.

## Baseline (287.1)

Before this task (the build after 117.4), release unless noted.

- **Compile time** is measured on the runtime module, the largest body of code through the egress: SSAIR generation
  2,082 ms, inlining 37, constructor threading 20, egress 76, LLVM optimization 707, code emission 721. It is built
  optimized in every configuration. An entry module is too small to time: `loop_kernels` takes 4 ms in the egress,
  45 in optimization, 57 in emission.
- **IR before optimization**, the entry module in a debug build:

  | program | instructions | `insertvalue` | `extractvalue` | `alloca` | enum slots |
  |---|---|---|---|---|---|
  | `benchmarks/loop_kernels` | 3,746 | 90 | 325 | 104 | 29 |
  | `practice/gen/richards` | 1,920 | 93 | 119 | 41 | 35 |
  | `benchmarks/binary_tree` | 642 | 30 | 78 | 22 | 2 |
  | `benchmarks/frames_strings` | 1,214 | 60 | 174 | 5 | 0 |
  | `examples/enums` | 396 | 10 | 48 | 28 | 23 |
  | `examples/generics` | 457 | 42 | 48 | 18 | 0 |

- **Debug-build speed of the kernels** (ms, median of 5): `sieve` 134, `matmul` 185, `sum` 1,948, `count` 2,527,
  `probe` 11, `insertion` 92, `bytes` 142, `spectral` 10. Release: 54, 40, 15, 15, 6, 30, 49, 3.

## Design (287.1)

### The representation

The egress keeps a struct or enum SSA value as its scalars: its LLVM type's elements in order, nested structs and
arrays flattened, as 285.2's block parameters already are (`scalarTypes`). A `Bool` field is its storage byte, an
enum is its layout's elements (below), `String` its two words. Reading a value's scalars costs nothing; an aggregate
is built only where LLVM needs one, by `insertvalue`, which InstCombine folds into its users.

### Enums on scalars

- **Tag only.** One scalar, the tag.
- **Over extra inhabitants.** The payload case's fields' scalars. `makeEnum` of the payload case is its fields; of an
  empty case, zeros with the extra-inhabitant scalar set to `(first + k) << shift` (a reference's is the constant
  address `k`). `enumTag` reads the extra-inhabitant scalar in place: a reference is compared with null when the
  enum has one empty case at address 0 (`Option` of a reference), and otherwise taken as an integer and compared,
  as spare bits already are. `extractPayload` picks the field's scalars.
- **Tagged** and **spare bits.** The payload region's words, then the tag (tagged). `makeEnum` packs a case's fields
  into the words they lie in, `extractPayload` unpacks them, `enumTag` picks the tag or untags the reference. How the
  packing is done is the second decision below.

### Boundaries

- **Calls and returns** build the aggregate from the scalars and take a result apart with `extractvalue`, until 286
  splits parameters; results stay aggregates.
- **Loads and stores** go from and to scalars directly: `loadValue` and `storeValue` skip the aggregate they build
  and take apart today.
- **Block parameters** pass scalars with no `assemble`.
- **Homes.** A homed value is stored as its scalars and read back through `loadReloading`, its conditional words
  volatile, as today. Which reads go to the home is unchanged, so rooting is unchanged. Conditional words held in
  registers across safepoints are [179](179-value-level-gc-classification.md)'s.
- **The erased ABI** holds a composed value by buffer, unchanged.
- **Helpers** read the words they need (`strLen` word 1, `markBuffers` the fields that hold buffers).

### `!nonnull` on references

A reference scalar loaded with 285.4's facts (`loadValue(of:)`) states `!nonnull` where a value of the loaded type
always holds a reference there: a reference field of a struct or of an object. Not in an enum's payload: an enum
over a reference's extra inhabitants keeps its empty cases in it (null among them), and an empty case zeroes the
whole payload; nor in a tagged or spare-bit region word. A reference field holds null in no valid value: an object's
fields are written before they are read, a moving collection writes the new address, and an array lends an element
in place (276) without clearing it. Read in place and stated `!nonnull`, an `Option` of a struct holding a reference
tests its case as an `Option` of a `Bool` does after 285.4, and the `Array<Pair>` loop gets its trip count.

### Decisions

**Decided: in steps (1B), and payloads packed in registers (2A).** In steps, each step is measured and the suite
holds between them, and a regression bisects to a step; Swift's IR generation builds aggregates at its boundaries in
the same way. In registers is the IR optimized builds already have once SROA removes the slot, and SROA runs before
the statepoint rewrite, so the collector sees what it sees today; a slot would keep two paths and debug builds'
slots.

1. **How the egress moves to the representation.**
   - **A. All at once.** The value map holds scalars for every struct and enum value, and every reader of `val` is
     converted in one change.
   - **B. In steps.** The value map holds a value's scalars beside it; `val` builds the aggregate for a reader not
     yet converted, and a converted reader takes the scalars. Each step is measured, and a step's readers fall back
     to `val` until converted.
2. **How a tagged or spare-bit payload is packed into its words.**
   - **A. In registers.** A narrow field is shifted and masked into its word, a `Double` bit-cast, a reference in an
     `i64` word converted with `ptrtoint` and back with `inttoptr`. Optimized IR has the same today, after SROA
     removes the slot.
   - **B. A slot where a word is shared or reinterpreted**, registers where each word is one field of its type. The
     slots stay for SROA, in debug builds too.

### Phases (a proposal)

- **287.2** The representation and struct values: `makeStruct`, `extractField`, loads and stores, block parameters,
  homes; aggregates built at calls, returns and readers not yet converted.
- **287.3** Enum values on scalars, by layout; no slot round trip; an enum's case read in place.
- **287.4** `!nonnull` on references; the `Array<Pair>` loop at its `while`'s speed.
- **287.5** The helpers read scalars.
- **287.6** Measure against the baseline.

## Work

- **287.1** Design, with a survey of every site that reads or builds a struct or enum value, and a baseline: compile
  time (release and debug), IR size before optimization, debug-build speed of the kernels. **Done** (above).
- **287.2** The representation and struct values. **Done.**
  - `SSAIRToLLVM.exploded` holds a value's scalars and LLVM type beside `values`. `scalars(_:)` reads them (a
    homed value's from its home, an aggregate taken apart), `val` builds the aggregate for a reader not yet
    converted, and `defineScalars` defines one and writes its home. `LLVMGen.loadScalars`, `storeScalars`,
    `scalarsOf`, `assemble` and `scalarCount` (`LLVMGenLayout.swift`) are what `loadValue` and `storeValue` build
    on.
  - As scalars: `makeStruct` (`structScalars`), `extractField` (a slice), SSAIR `load` and `store`, barriered field
    stores (`storeField`, and `storeFieldMaybeOutsideHeap`, which stored an aggregate whole until now),
    array-element stores, block parameters, homes, and the fold of a global's initializer.
  - Found in the step: a field read from a homed value must read the home, which holds the words a collection
    rewrote (`shape/agg_param` under collection stress failed until it did).
  - Full suite 4,559 of 4,560. The one is `select-stress-stack-move`, intermittent: a bug that predates 285
    ([288](288-select-stack-move.md)), which this step's debug code hits more often.
  - IR before optimization (as in *Baseline*): `loop_kernels` 3,746 → 3,730 instructions, `binary_tree` 642 → 616,
    `examples/generics` 457 → 425, `richards` 1,920 → 1,908, `frames_strings` 1,214 → 1,202; `examples/enums`
    396 → 418. A reader not yet converted builds the aggregate at each use, which a debug build keeps (InstCombine
    folds it in release); 287.3–287.5 convert them. Debug-build kernels and release kernels as before.
- **287.3** Enum values on scalars, by layout. **Done.**
  - `enumScalars` builds a named enum's value as its scalars with no slot: tag only, the tag; over extra
    inhabitants, the payload case's fields, or zeros with the case's extra inhabitant in its scalar; tagged and
    spare bits, the case's fields packed into the words they lie in (`packWords`: a field filling its word
    converted to the word's type, a reference in an `i64` word by `ptrtoint`; narrower fields shifted to their
    bytes and or'd), then the tag, or the case in the reference's low bits.
  - `enumTag` and `payloadScalars` read only the scalars they need, in place; `unpackLeaf` is `packWords`'s
    inverse. An enum whose one payload-free case is a null reference (`Option` of a reference) compares the
    reference with null.
  - A value's scalars are read by range (`scalars(_:_:)`, `LLVMGen.scalarsOf(only:)` and `loadScalars(only:)`), so
    a homed value's home is loaded only at the words a read needs, `extractField`'s included.
  - Unchanged: the erased paths (a value held by buffer), and the channel and `select` receive slots, which the
    runtime writes through.
  - IR before optimization (as in *Baseline*): no enum slot left in the six programs. `richards` 1,908 → 1,534
    instructions (41 → 6 allocas), `examples/enums` 418 → 228 (28 → 5), `binary_tree` 616 → 566, `loop_kernels`
    3,730 → 3,643; `frames_strings` and `examples/generics` as after 287.2. Debug-build and release kernels, the
    benchmarks and compile time as before.
  - Full suite, five runs: two passed all 4,560; the other three failed one case each, `task-library-stack-move`
    (a hang, a crash) in the two whose output was kept. That is [288](288-select-stack-move.md)'s bug, from before
    287, which this step's debug code makes show in debug builds (the evidence is in 288).
  - Fixed in 288: a zero-sized payload field (an `Option<Void>`'s, a `Task<Void>`'s result) has a placeholder byte
    for storage, which lies in no word of the payload, and `payloadScalars` returned no value and no error for it,
    so `select_stress` failed to compile in release. It reads as zero now, and makes no leaves when its enum is
    built; suite case `enum-layouts/empty_fields`.
- **287.4** `!nonnull` on references. **Done.**
  - `ShapeEnv.nonNullReferences`: a reference at 0, and a struct's reference fields at their offsets, nested ones
    too; none in an enum. The loads that state 285.4's ranges state it (`loadScalars`); `measure.no_nonnull`
    (config `measure_no_nonnull`) turns it off, for comparison.
  - The `Array<Pair>` loop was already at its `while`'s speed in release, before this step: 35 ms against 34 for
    200 passes over a million elements, and an `Array<Plain>` loop (two `Int`s) 35. Known-constructor threading
    (117.4.3) removes the `.none` test the fact was to fold. Neither loop vectorizes: a sum of one field of a 16-byte
    element is strided, and LLVM keeps it scalar, unrolled by two. A debug build's `for` loops (2.1 s against the
    `while`'s 0.14) pay for the call to `next`, which no load fact reaches.
  - Release builds of ten programs (the six of *Baseline*, `frames_tree`, and the kernels `pairtime` and `refsum`
    in the scratch workspace) have the same instructions and null tests after optimization with and without the
    fact. The null tests left (31 in `richards`) test `Option` references, which hold null. The fact's use is
    [286](286-scalar-parameters.md)'s: a split parameter carries it as `nonnull`.
  - Full suite: all 4,614 pass.
- **287.5** The helpers read scalars. **Done.**
  - `strLen` reads a `StringBase`'s `word1` alone and `strPtr` its two words, from the value's scalars; `print`, the
    string builtins and the runtime's literal copy and fatal-error paths pass the value itself. The builtins that
    make a `StringBase` (`__stringAllocHeap`, `__stringSmallConcat`) define their result as its two words
    (`stringBuiltinWords`); the small concat zeroes and loads its slot word by word.
  - `markBuffers` works on a value's scalars: a struct's field and an enum's payload are slices of them, and an SSA
    value holding no array reads none. `copyValue` of a value held as scalars is the same scalars.
  - A value stored whole (a lifted body's result, the fields of a residual generic struct or enum, a channel's or a
    `select`'s sent value, a raw store) is stored from its scalars. A stored field's getter on a struct value
    (`storedGetterScalars`) is a slice of the receiver's scalars, and its setter stores the new value's through the
    barriered stores.
  - In the six programs, every aggregate the egress builds goes to a call or a return, which
    [286](286-scalar-parameters.md) splits; none is taken apart again. IR before optimization: `loop_kernels`
    3,643 → 3,633, `examples/generics` 425 → 403, the rest as after 287.3.
  - Full suite: all 4,614 pass. Unit tests pass, but for `planner_tests`, whose golden plans predate the `core`
    package and the runtime's later files.
- **287.6** Measure against the baseline. **Done.**
  - Compile time, the runtime module in release (median of 5 fresh builds): SSAIR generation 2,052 ms (2,082 at
    the baseline), inlining 36 (37), constructor threading 20 (20), egress 76 (76), LLVM optimization 694 (707),
    code emission 710 (721). Unchanged.
  - IR before optimization, the entry module in a debug build (baseline → now):

    | program | instructions | `insertvalue` | `extractvalue` | `alloca` | enum slots |
    |---|---|---|---|---|---|
    | `benchmarks/loop_kernels` | 3,746 → 3,633 | 90 → 78 | 325 → 340 | 104 → 75 | 29 → 0 |
    | `practice/gen/richards` | 1,920 → 1,534 | 93 → 35 | 119 → 50 | 41 → 6 | 35 → 0 |
    | `benchmarks/binary_tree` | 642 → 566 | 30 → 0 | 78 → 48 | 22 → 20 | 2 → 0 |
    | `benchmarks/frames_strings` | 1,214 → 1,202 | 60 → 54 | 174 → 168 | 5 → 5 | 0 → 0 |
    | `examples/enums` | 396 → 228 | 10 → 3 | 48 → 25 | 28 → 5 | 23 → 0 |
    | `examples/generics` | 457 → 403 | 42 → 18 | 48 → 22 | 18 → 18 | 0 → 0 |

    The `insertvalue`s left build call arguments and returned values; the `extractvalue`s left take apart
    aggregate parameters where they are read (150 of `loop_kernels`' 340, whose count rose with that) and the
    overflow checks' results. [286](286-scalar-parameters.md) removes the parameters' and arguments'.
  - Debug-build kernels (ms, median of 5): `sieve` 137, `matmul` 185, `sum` 1,946, `count` 2,539, `probe` 11,
    `insertion` 92, `bytes` 142, `spectral` 10, as at the baseline (134, 185, 1,948, 2,527, 11, 92, 142, 10).
  - Release, against the `after-285.4` snapshot, interleaved, median of 11, outputs alike: no kernel or benchmark
    slower. The benchmarks are within 2% (`frames_tree` −0.7%, `frames_strings` 0, `frames_loops` +0.3%,
    `frames_fib` −0.9%, `frames_mutating` +0.1%, `binary_tree` −1.2%, `micro_dispatch` +1.1%, `mem_routines` −0.9%,
    `alloc_live` +0.9%); the kernels' gains are 117.4's (`sum` 81.7 → 15.7 ms, `count` 74.5 → 15.5, `probe` 8.1 →
    6.3, `insertion` 32.1 → 31.8).
- **Acceptance:** the `Array<Pair>` loop above at its `while`'s speed (met before 287.4, by 117.4.3); no kernel or
  benchmark slower; compile time measured against the baseline; the full suite, its GC-stress and moving-collector
  legs included, green. Met (287.4–287.6).

## Dependencies & relationships

- **After** [285](285-scalar-aggregates.md). **Independent of** [286](286-scalar-parameters.md); with both done, an
  aggregate remains only where a result is returned.
- **Touches** [176](176-shaped-gc-roots.md) (shaped homes), [178](178-runtime-gc-performance.md).2 (volatile shaped
  loads), [179](179-value-level-gc-classification.md) (conditional words in registers).

## Refs

Swift IRGen's `Explosion` (`lib/IRGen/Explosion.h`); Go's SSA `decompose` pass; LLVM, *Performance Tips for Frontend
Authors* (aggregate values).
