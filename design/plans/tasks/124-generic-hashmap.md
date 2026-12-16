# Generic hash map

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · blocked` · **Size:** M ·
**Status:** blocked (D6 spill) · **Source:** deferred.md (2026-08 session)

## What

No hash map exists today; the earlier hand-written benchmark map (concrete keys, built on C builtins)
was removed in favor of a real `std` one. The
real generic map recreates the **category-3 FCA** case in two ways:
- a generic value type,
- reading a whole array element by value (`let e = a[i]` mixing values + refs).

## Blocked on

The **D6 spill** (`c-types.md` §3.4) — whole-aggregate value reads. Same blocker as
[tuples](109-tuples.md).

Checked with the compiler after 281: a generic function reading whole elements of an
`Array<Entry<String, Tag>>` by value (`let e = entries[i]`, a struct mixing a `String`, a class reference and an
`Int`), and a copy of the array written through such an element, print the right values, also under
`NOMU_GC_STRESS=1`. The blocker looks cleared; confirm with suite cases when 124 starts.

## Open (beyond the blocker)

The eventual map's algorithm (swiss-table or otherwise) and whether it lives in the C `core` floor or
in Nomu is undecided — see [SIMD](126-simd.md) (swiss-table control-byte scan) and
[stdlib-core](120-stdlib-core.md).

## Steps

- **124.1** `Hashable`, refining `Equatable` (from [274](274-operators-as-functions.md).7): the interface the map's keys
  conform to, decided with the table. Open: its shape, `fun hash() -> Int` or a `Hasher` value threaded through
  (`fun hash(into h: Hasher) -> Hasher`), which lets the table own the seed and the algorithm; the algorithm; the
  scalars' and `String`'s conformances in the prelude, as their `Comparable` ones are; `Array<T>: Hashable`, which
  needs where-clauses ([269](269-generic-language-features.md).2).

## Refs

deferred.md "Generic hash map / whole-aggregate element reads"; `c-types.md` §3.4 (D6 spill).
