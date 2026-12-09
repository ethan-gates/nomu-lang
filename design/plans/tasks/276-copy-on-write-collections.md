# Copy-on-write collections

**Avenue:** Usability + Performance · **Type/Lifecycle:** `language-feature · runtime · needs-design` · **Size:** L ·
**Status:** direction agreed (from [123](123-move-semantics.md).5); the mechanism below is proposed, 276.1 agrees
it · **Source:** [123](123-move-semantics.md)'s go-or-no-go, which rejected ownership annotations.

## What

Collections become values with Swift's semantics: assignment shares the buffer, and a mutation copies it first
when it is shared. `Array` changes from a reference (a handle and a buffer, `c-types.md` §3) to a single pointer to
a buffer that holds the count, the capacity and the elements. The map, `Set` and `String`'s mutation path
([121](121-string-utf8-model.md)) follow the same rules.

## Why

- **Value semantics:** a struct holding an array behaves as a value, `let` means unchanging, arrays can be keys
  and set elements, and a parameter cannot change during a call.
- **Crossing fibers:** an `Array` is shareable when its elements are, by the structural rule, and crosses by sharing
  its buffer. Today a mutable collection cannot cross at all.
- **Performance:** one allocation and one indirection per array instead of two; copies are lazy; a mutated buffer
  is known to be unshared, which tells LLVM it aliases nothing.
- **No ownership in the language:** 123 found that annotations reach into types, closures, generics, concurrency
  and the collector.

The cost is the copy at a mutation of a shared value. Parameters are `let`, so inside a function it comes only
from a `var` initialized from something that still holds the value, or from mutating a value after sharing it.
Both start at a point the compiler can see and report.

## Mechanism (proposed)

Neither collector can say whether a buffer is shared right now: tracing keeps no counts, and LXR's counts leave
out stack references and are applied in batches. Instead:

- **A shared bit** in the buffer's header word, set wherever a second live holder is created: binding or assigning
  from a name still used afterwards, storing into a field or a collection, capturing, returning a stored value,
  and copying a value that contains buffers (an element of a copied buffer of arrays, a struct, an unknown `T`
  through its pointer map). A last-use transfer is a move and sets nothing (`inference.md`, form 1). The bit is
  never cleared by the mutator. One rule in the lowering, at every copy of a value holding buffers, as Swift turns
  `copy_value` into a retain.
- **A lent bit** for an argument read from a place other code can reach during the call (a class field, a captured
  variable, an element of either): set before the call, cleared after by whoever set it. Without it, the callee
  could see its parameter change; marking instead would make `log(obj.items); obj.items.append(x)` in a loop copy
  every time. Elided when the callee cannot reach the place; plain locals never need it.
- **A mutation copies** when either bit is set, into a fresh unmarked buffer, then mutates in place. The test is
  hoisted out of loops: after the first mutation the buffer is unshared.
- **The collector restores uniqueness:** during a collection it counts references to each buffer up to two and
  clears the shared bit on buffers reached once (one-bit reference counts restored by the collector: Wise and
  Friedman, 1977; Stoye, Clarke and Norman, 1984). A copying nursery sees every reference to a young buffer, so it
  is nearly free there; old buffers wait for a major collection.
- **Inferred consuming parameters** (later): the caller passes a hidden bit meaning "that was my last use", so a
  callee's `var local = param` mutates in place. Swift needs the `consuming` keyword for this.

**Soundness.** A buffer that might be shared is never mutated in place. A missed mark breaks value semantics, and
across fibers it would be a race on the elements, where a torn multi-word value could break memory safety, so
marking stays one mechanical rule. Unmarked buffers belong to one fiber. Two fibers may mark the same inner buffer
through an outer buffer they share, so setting the bit is a relaxed atomic; other writes to the header word happen
under a stop or from the owning fiber, a constraint on LXR's design ([127](127-lxr-collector.md)): concurrent
marking and counting keep their state in side metadata.

**Mutation through a class field** (`obj.items.append(x)`) is copy-in and copy-out of one word, storing back only
when the buffer changed. A user's mutating method that reaches the same field during the mutation would lose its
write; whether that traps (a header flag, as Swift checks class properties at run time) or keeps the copy-in and
copy-out meaning is open (276.1).

**Compared with Swift:** the bit test, the marking store and the absence of releases cost less than Swift's
counts. One cost is extra: a share that ends at run time, before the collector sees it, still costs one copy.

## Follow-ups

- **Lints** naming the share and the mutation that copies: a `var` from a parameter, copies that always happen
  inside loops, read-modify-write through a field (`var t = obj.items; …; obj.items = t`).
- **A run-time copy report** (`NOMU_COPY_REPORT=1`, like the leak report): bytes copied by call site.
- **Mutation through computed properties:** a getter returning a stored array is a second holder, so each append
  through the property copies. Swift's answer is `modify` accessors that `yield` (a syntax addition, needs
  agreement); a getter and setter wrapping a stored field could also be treated as direct access where the compiler
  sees both.
- **A strict mode** in a module's configuration, where any site that may copy is an error unless the copy is marked
  as intended (spelling open), if programs show the need.
- **`inout` parameters** (a syntax addition, needs agreement) if mutating a caller's collection through a function
  proves common.

## Interactions

- [121](121-string-utf8-model.md): `String` mutation and the `StringBuilder` use the same bits.
- [185](185-substring.md): a `Substring` holds its base buffer, so it is a holder (or a lend, if scoped).
- [180](180-managed-buffer.md), [181](181-array-managed-buffer.md): the bits live in the `ManagedBuffer` header word;
  bits 37–63 are unused today, and the heap verifier's header rule must allow them.
- [124](124-generic-hashmap.md): the map's storage.
- [275](275-higher-order-functions.md): a lazy stage holds its source as a value (F4).
- [274](274-operators-as-functions.md): `+=`.
- `inference.md` forms 1 and 2 elide the marking and the test where they prove uniqueness.

## Steps

- **276.1** Agree the mechanism and the open question on mutation through class fields.
- **276.2** The buffer header bits and the single-pointer `Array`; the verifier's header rule.
- **276.3** Marking in the lowering, including copies of unknown `T` through the value witness table.
- **276.4** The lent bit.
- **276.5** The collector restoring uniqueness (nursery first).
- **276.6** `Array` shareable when its elements are (`Shareability.swift`).
- **276.7** The lints and the copy report.

## Refs

[123](123-move-semantics.md) (the investigation and its no-go); `memory-model.md` §6.3; `inference.md` (uniqueness
forms 1 and 2); `c-types.md` §3; `concurrency.md` §5.
