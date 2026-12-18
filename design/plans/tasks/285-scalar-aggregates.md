# Struct and enum values as scalars in the egress's LLVM IR

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · gc` ·
**Size:** L · **Status:** needs-design · **Source:** [117](117-loop-improvements.md).4.2: an array `for` loop is 7× its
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

## Design questions

1. **Scope.** Block parameters only (one phi per field, the aggregate rebuilt where something needs it whole); every
   struct and enum SSA value (the egress keeps a value as its fields throughout, as rustc's scalar pair does); or
   aggregates in memory for SROA (Clang's way). Also function parameters and results, which carry aggregates today
   (a `String` parameter is `{ i64, i64 }`), and so the cross-module calling convention.
2. **Conditional content.** A word that holds a reference only under some tags: an enum payload word shared between
   cases, typed `i64` ([260](260-enum-layout.md)), and `String`'s words, read through shaped homes
   ([176](176-shaped-gc-roots.md)). Split out, such a word still needs the shaped-root handling; which representation
   carries it, and how the shaped homes' volatile loads ([178](178-runtime-gc-performance.md).2) fit.
3. **References and the statepoint rewrite.** `rewrite-statepoints-for-gc` tracks scalar pointers and skips
   references inside aggregates (an assert); `nomu-split-reference-aggregates` (`ReferenceAggregates.cpp`) pulls them
   out after optimization. With scalars from the start, whether that pass, and I10, are still needed.
4. **Large values.** Where a value is too wide to keep as scalars (`nomu-indirect-large-values`), and how it meets
   this.
5. **Debug info** for a value split across scalars.

## Weighed and set aside: threading known constructors in SSAIR

A pass after `Inline` that, when a block receives an enum a predecessor built with `makeEnum` and tests its tag at
once, branches that predecessor straight to the matching case (Swift's SIL jump threading on `switch_enum`, GHC's
case-of-known-constructor). It fixes this one pattern, before LLVM; each other pattern above would want a pass of its
own. Its lasting value is to escape analysis, which counts any `makeEnum` operand as escaping, so an object returned
in an `Option` stays on the heap; [148](148-ssair-optimizer-tier.md).1's precise escape query reaches the same by
relaxing aggregate containment. Kept in 148 as an evaluate item.

## Work

- **285.1** Design: answer the questions above, with a survey of the egress's aggregate sites (`SSAIRToLLVM.swift`:
  `makeStruct`, `makeEnum`, `extractField`, `enumTag`, `extractPayload`, block parameters as phis; function
  parameters and calls; `LLVMGenLayout.swift`, `Shape.swift`).
- Further phases follow the design.
- **Acceptance:** `for x in a` sums at its `while`'s speed (14 ms in the micro-test above; 117.3's `sum` and `count`
  kernels); no kernel slower; the full suite, its GC-stress and moving-collector legs included, green.

## Dependencies & relationships

- **Unblocks** [117](117-loop-improvements.md).4.2.
- **Touches** [176](176-shaped-gc-roots.md) (shaped values), [260](260-enum-layout.md) (payload words),
  [178](178-runtime-gc-performance.md).2 (volatile shaped loads), [148](148-ssair-optimizer-tier.md).1 (I10, scalar
  promotion of by-value fields).

## Refs

LLVM, *Performance Tips for Frontend Authors* (aggregate values); rustc's `ScalarPair` layout; Clang's aggregate
lowering through memory and SROA; Swift SIL's `switch_enum` jump threading.
