# Struct and enum parameters as scalars: the calling convention

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · abi · gc` ·
**Size:** L · **Status:** 286.1 done (the measured case does not move in release); set aside until [290](290-local-linkage.md) and [291](291-noalias-allocations.md) · **Source:** 285.1, which chose B′ (values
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

## Measured case (286.1)

`benchmarks/scalar_params`: three kernels, each in two forms. The `…Struct` callee takes
`struct Ref { let cell: Cell; let k: Int }`; its `…Scalars` twin takes `cell` and `k`, the parameters a split gives
it. Each callee is too large for either inliner and branches on a key known only at run time. Each kernel makes 100
million calls in a loop that reads `cell`'s fields around the call.

- **read**: the callee reads through the reference and writes nothing.
- **write**: the callee also writes a field of another object it takes.
- **hold**: the callee runs almost nothing; the caller holds the reference across the call.

Release, ms, the range over five passes in one run:

| kernel | struct | scalars |
|---|---|---|
| read | 38–39 | 37–40 |
| write | 85–86 | 85–87 |
| hold | 146–156 | 146–157 |

- **The callers' code is the same in both forms.** In read, LLVM infers `memory(read)` for the callee taking the
  struct, so the load after the call is forwarded from the store before it and `cell.w`'s load leaves the loop, as
  in the scalar form. In write, both forms reload `cell`'s fields after the call: the callee writes through `log`,
  which may be `cell`. Hold's machine code is identical. The one difference is in write's struct form, which keeps a
  second relocated copy of the reference (the aggregate's, beside the caller's own) and so one more spill and reload
  per call.
- **The facts are inferred, and nothing reads them.** Split (seen under `measure_no_statepoints`, which keeps the
  attributes the statepoint rewrite drops), the reference parameter gets `nofree readonly captures(none)`, the callee
  narrows from `memory(read)` to `memory(argmem: read)` (write: from `memory(read, argmem: readwrite)` to
  `memory(argmem: readwrite)`), and the callers' own parameters gain `captures(none)`. Alias analysis applies an
  argument's `captures(none)` and `readonly` to an object it can identify (an `alloca`, a `noalias` call's result, a
  `noalias` argument) that nothing captured before the call. No managed object is one: a heap object's address comes
  from the inlined bump allocator's cursor, and a frame-promoted object reaches its uses through `adoptManaged`'s
  `asm`. TBAA would reach no further: alias analysis compares a call with a location through the call's arguments,
  which carry no type tag.
- **Dead fields across calls need local linkage.** Every user function has external linkage (prelude functions
  weak-ODR), and dead-argument elimination, argument promotion and interprocedural constant propagation work on local
  functions only. `private` and `internal` functions are module-local (`modules.md`, *Visibility*), apart from test
  modules, which reach their target's non-public API.
- **Real programs pass aggregates out of line only as `String`.** In release builds of `loop_kernels`, `richards`,
  `binary_tree`, `frames_strings` and `frames_tree`, every out-of-line call with an aggregate argument passes a
  `String`, two integer words: 11 in `loop_kernels` (`report`, `bytes`, `String.count.get`), 27 in `frames_strings`
  (`String.byte`, `String.count.get`, `check`), none in the other three. A split `String` would carry its tag word's
  `range` and no other fact.
- Back to back, the second of the two write kernels takes three times as long in either form (about 275 ms), an
  effect of the machine; the benchmark runs them apart.

## Decision (286.1)

**Decided: B.** 286's gains all rest on argument facts LLVM can use, which need an identified object or a local
function, and each of those pays on its own: `noalias` separates a new object's fields from other objects inside a
function; local linkage opens dead-argument elimination, argument promotion, interprocedural constant propagation
and the inliner's last-call bonus. They are [290](290-local-linkage.md) (local linkage, first) and
[291](291-noalias-allocations.md) (`noalias` allocations). 286 returns after both, measured on `scalar_params`,
whose kernels then need two callers for each callee (a local function with one caller is inlined) and, for 291, an
object allocated in the caller.

- **A. Build 286 as designed.** Every signature and call passes scalars up to the budget. Today it saves a spill and
  a reload per call where a caller holds a struct's reference twice, and puts facts on parameters for later work.
  Size L: direct, indirect and closure calls, witness thunks, value witnesses, entry adapters, the erased ABI's
  concrete parameters, actor messages, fiber entry, `self` by value, and `nomu-indirect-large-values`' rule.
- **B. Set 286 aside behind the work that lets LLVM use argument facts**, each piece its own task, measured on its
  own: a fresh allocation's result as an object LLVM identifies (`noalias`), which also separates a new object's
  fields from every other object's inside a function; and local linkage for functions no other module calls, which
  dead-argument elimination, argument promotion, interprocedural constant propagation and the inliner's bonus for a
  local function's last call need. 286 returns once one is in, measured on `scalar_params`, which then shows what a
  split adds.
- **C. Close 286.** B′ ends at 287, with parameters as aggregates, and this finding recorded.

## Work

- **286.1** Design, with a measured case first: an out-of-line call in a loop, taking a struct that holds a
  reference, where the caller reads through the reference around the call. The number this task must move. **Done**
  (above): the case does not move in release; set aside behind 290 and 291 (B).
- Further phases follow the design.
- **Acceptance:** 286.1's case faster; no kernel or benchmark slower; the full suite, its GC-stress and
  moving-collector legs included, green.

## Dependencies & relationships

- **After** [285](285-scalar-aggregates.md), [290](290-local-linkage.md) and [291](291-noalias-allocations.md).
  **Independent of** [287](287-egress-value-explosion.md): a call extracts
  a value's scalars and a function rebuilds an aggregate from its scalar parameters, both folded by InstCombine.
- **Touches** `nomu-indirect-large-values` (`LargeValues.cpp`), `LLVMGenWitness.swift`, `LLVMGenValueWitness.swift`,
  `LLVMGenCallables.swift`, the erased ABI (`internals/backend.md` §4), [176](176-shaped-gc-roots.md) (shaped
  values).

## Refs

Swift's native calling convention (`swiftcc`) and IRGen's `Explosion`; Go's register-based ABI (`abi-internal.md`);
rustc's `ScalarPair` arguments; LLVM LangRef, parameter attributes.
