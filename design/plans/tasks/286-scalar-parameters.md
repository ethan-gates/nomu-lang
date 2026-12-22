# Struct and enum parameters as scalars: the calling convention

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · abi · gc` ·
**Size:** L · **Status:** not started; after [285](285-scalar-aggregates.md) · **Source:** 285.1, which chose B′ (values
as scalars across calls and inside the egress) as the end state and split it into 285, 286 and 287.

## What

A struct or enum parameter becomes one LLVM parameter per scalar of its type, up to a register budget; above the
budget the value goes by address. Results stay aggregates, LLVM's only multi-value return. Swift's native calling
convention passes a value this way (its explosion), Go's register ABI passes a struct's fields in separate registers
when they all fit, and rustc passes a value of up to two scalars as two arguments.

## Why

The machine code for an argument stays the same: SelectionDAG already gives each element of an aggregate argument
its own register. The change is in what LLVM knows about a call it leaves out of line.

- **Facts about references inside a value.** LLVM puts `captures(none)`, `readonly`, `noalias` and `nonnull` on
  pointer parameters only, and `memory(argmem: …)` covers memory reached through pointer parameters only. A
  reference inside an aggregate parameter gets none of these, so the caller assumes the callee keeps and writes
  through it: values loaded through the reference are reloaded after the call, and stores before the call stay. As
  its own `ptr addrspace(1)` parameter, the reference gets them inferred, as an array parameter does today.
- **Facts the egress states.** `range` on an integer scalar by [285](285-scalar-aggregates.md).4's rules (a `Bool`,
  an enum's tag, `String`'s tag word), `nonnull` on a reference by [287](287-egress-value-explosion.md)'s, `noundef`.
  Loads state them today (285's *Spare values at a join*); a parameter carries them across a call LLVM leaves out of
  line.
- **Dead fields across calls.** Dead-argument elimination removes an unused parameter of a local function; an
  aggregate parameter goes whole or stays whole. Split, a callee that reads one field of a struct lets the caller
  skip computing the others.
- **References at stops.** A reference in a parameter is a root `rewrite-statepoints-for-gc` sees directly, so
  `nomu-split-reference-aggregates` has less to do. It stays for call results and LLVM's own aggregates.

## Design questions

1. **The budget.** How many scalars a parameter keeps in registers, against arm64's eight integer and eight vector
   argument registers, and how it meets `nomu-indirect-large-values`, which counts large parameters per type
   (`StackParameterWords`) and needs its rule restated over scalars.
2. **Which calls.** Direct, indirect and closure calls; witness thunks and value witnesses; entry adapters; the erased
   ABI's concrete parameters of compiled-once bodies; actor messages; fiber entry; `self` by value. A mutating
   receiver is already an object and an offset. Calls into C keep the C ABI.
3. **Shaped values.** A `String` parameter becomes two `i64` parameters; a homed parameter's home is seeded from
   its scalars.
4. **Facts per scalar**: 285.4's ranges and 287's `nonnull` as parameter attributes, and which others to state.
5. **Debug info** for a split parameter (`DW_OP_LLVM_fragment`), once variables get debug info.

## Work

- **286.1** Design, with a measured case first: an out-of-line call in a loop, taking a struct that holds a
  reference, where the caller reads through the reference around the call. The number this task must move.
- Further phases follow the design.
- **Acceptance:** 286.1's case faster; no kernel or benchmark slower; the full suite, its GC-stress and
  moving-collector legs included, green.

## Dependencies & relationships

- **After** [285](285-scalar-aggregates.md). **Independent of** [287](287-egress-value-explosion.md): a call extracts
  a value's scalars and a function rebuilds an aggregate from its scalar parameters, both folded by InstCombine.
- **Touches** `nomu-indirect-large-values` (`LargeValues.cpp`), `LLVMGenWitness.swift`, `LLVMGenValueWitness.swift`,
  `LLVMGenCallables.swift`, the erased ABI (`internals/backend.md` §4), [176](176-shaped-gc-roots.md) (shaped
  values).

## Refs

Swift's native calling convention (`swiftcc`) and IRGen's `Explosion`; Go's register-based ABI (`abi-internal.md`);
rustc's `ScalarPair` arguments; LLVM LangRef, parameter attributes.
