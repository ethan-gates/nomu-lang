# Copy-on-write collections

**Avenue:** Usability + Performance · **Type/Lifecycle:** `language-feature · runtime · needs-design` · **Size:** L ·
**Status:** mechanism agreed (276.1); single-pointer `Array` and header bits built (276.2); marking and moves built (276.3); the lent bit built (276.4); mutating calls on fields and elements and their window built (276.5.1–276.5.3); 276.5.4 deferred to 275; the collector restoring uniqueness built (276.6); `Array` crossing fibers built (276.7); the copy lint and the copy report built (276.8); 276.9 and 276.10 in the performance phase · **Source:** [123](123-move-semantics.md)'s go-or-no-go, which rejected ownership annotations.

## What

Collections become values with Swift's semantics: assignment shares the buffer, and a mutation copies it first
when it is shared. `Array` changes from a reference (a handle and a buffer, `c-types.md` §3) to a single pointer to
a buffer that holds the count, the capacity and the elements. The map, `Set` and `String`'s mutation path
([121](121-string-utf8-model.md)) follow the same rules.

## Why

- **Value semantics:** a struct holding an array behaves as a value, `let` means unchanging, arrays can be keys
  and set elements, and a parameter cannot change during a call.
- **Crossing fibers:** an `Array` is shareable when its elements are, by the structural rule, and crosses by sharing
  its buffer. Before, a mutable collection could not cross at all.
- **Performance:** one allocation and one indirection per array instead of two; copies are lazy; a mutated buffer
  is known to be unshared, which tells LLVM it aliases nothing.
- **No ownership in the language:** 123 found that annotations reach into types, closures, generics, concurrency
  and the collector.

The cost is the copy at a mutation of a shared value. Parameters are `let`, so inside a function it comes only
from a `var` initialized from something that still holds the value, or from mutating a value after sharing it.
Both start at a point the compiler can see and report.

## Mechanism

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
- **A mutation copies** when the shared or lent bit is set, into a fresh unmarked buffer, then mutates in place.
  A mutation is a write to the buffer: an element store (a class element's reference included), a change to part
  of a value element, or a change of the count; a write through a class element changes the object, and copies
  nothing (`c-types.md` §3). In a loop that writes a local array and shares it with nothing, the test is hoisted
  out of the loop: the buffer is made unique before it, and the writes skip the test (SSAIR's `ArrayUniqueness`,
  [117](117-loop-improvements.md).2.1).
- **An exclusive bit** for a mutation that runs code the compiler cannot see while it writes the buffer in place
  (see "Mutation that runs unseen code" below).
- **The collector restores uniqueness:** during a collection it counts the holders of each buffer up to two and
  clears the shared bit on a buffer held once (one-bit reference counts restored by the collector: Wise and
  Friedman, 1977; Stoye, Clarke and Norman, 1984). A field or an element is one holder; a root counts as two,
  since one root slot can stand for several variables holding the same value (`let y = x` is one value in the
  compiled code), so a buffer a local holds keeps its mark. A copying nursery sees every reference to a young
  buffer, so it is nearly free there; old buffers wait for a major collection. A buffer outside the collected heap
  (a large buffer for now, the static empty array, a string literal in immortal space) carries the shared bit
  permanently, since the collector cannot see all its holders.
- **Inferred consuming parameters** (later): the caller passes a hidden bit meaning "that was my last use", so a
  callee's `var local = param` mutates in place. Swift needs the `consuming` keyword for this.

**Soundness.** A buffer that might be shared is never mutated in place. A missed mark breaks value semantics, and
across fibers it would be a race on the elements, where a torn multi-word value could break memory safety, so
marking stays one mechanical rule. A buffer is mutable in place only through a chain of unmarked holders from a
unique root. An inner buffer reached through a shared outer buffer is unmarked yet reachable from several fibers:
two fibers may mark it, or one may lend it while another marks it. So the mutator sets and clears these bits with
relaxed atomic read-modify-writes, where a plain store from one fiber could erase another's bit. Other writes to
the header word happen under a stop or from the owning fiber, a constraint on LXR's design
([127](127-lxr-collector.md)): concurrent marking and counting keep their state in side metadata.

**Mutation through a class field** (`obj.items.append(x)`) loads the buffer pointer from the field, tests the bits,
mutates, and stores the pointer back when the buffer changed. Nothing else runs in between, so it needs no more.

**Mutation that runs unseen code.** Some in-place mutations run code the compiler cannot see while they write the
buffer: a user's mutating method on an element (`obj.items[i].update(o)`, whose `self` points into the buffer), or
a closure passed to an in-place mutation (`sort(by:)`). Call that span the window. If code in the window reaches
the same place (a class field, a captured `var`), the place still holds the buffer being written, so
`let keep = obj.items` would mark it and then watch it change; across fibers that is a race on the elements.
Copy-in and copy-out of the one-word pointer does not prevent this. The rule, as Swift's run-time exclusivity
check on class properties:

- During the window the buffer carries the exclusive bit. Marking it (taking a copy that is kept) or mutating it
  through another path traps. Reading it, and lending it to a call, see its current state.
- The window ends by checking that the place still holds the buffer, which catches an assignment to the place
  during the window.
- A conflict visible at compile time is an error. Closures capture by value, so a closure that captures the `var`
  being sorted holds a copy and conflicts with nothing; the conflicts left go through class references (276.5.4).
- Inference elides the bit when the code in the window cannot reach the place: it touches no class field of that
  type and calls nothing unknown (276.9).

The trap tests ride on tests that already exist: the mutation test checks all three bits at once, and the
exclusive bit is checked on the marking slow path (when the shared bit is still clear).

**`self` inside a heap object.** A mutating method on an element or a class's struct field receives `self` as an
address inside a heap object (a buffer, or the class object for `obj.inner.update()`), and the method can allocate,
so a moving collection can move that object during the call. A mutating method on a struct or enum therefore takes
its receiver as a pair, the object holding it and the offset inside it ([123](123-move-semantics.md)'s X1), and
rebuilds `self` on entry as a pointer derived from the object, which the collector fixes along with it. A `self` on
a stack or in a global passes its own address as the object, with offset zero. A reference stored through `self`
takes the barrier on the object after a heap-range test, since the object may be a stack slot
([249](249-barrier-through-mutating-self.md)). The method writes the place itself, so the place stays the one
holder of the element's buffers.

Rejected: running the method on a stack copy of the element and storing it back, which changes no ABI and costs
nothing for a local receiver. The copy is a second, unmarked holder of the element's buffers for the length of the
call. For an element, the exclusive bit keeps code in the window from mutating them through the place, but a struct
held directly in a class field (`obj.inner`) has no buffer on its path to carry the bit: code in the window could
grow `obj.inner.list`, and the growing copy would leave the inner buffers held twice, unmarked.

**Order.** A mutating call evaluates the index expressions of its receiver's place first, in source order, then its
arguments, then begins the modify access and the window. An argument that reads the receiver's place is lent
(276.4), so the modify access copies the buffer and the argument holds still; an argument whose code mutates the
place (`xs[i].update(f())`) finishes before the access begins.

**Rejected: copy-in and copy-out, made sound.** The window would run on a copy of the element and write it back,
lending the element's buffers during the call, and a stdlib mutation would re-test the bits after each callback.
It never traps, but writes made through the place during the window are lost, and each such call copies the
buffers it mutates, so a loop of `obj.items[i].add(x)` is quadratic in the inner collection's size where inference
cannot clear the window.

**Compared with Swift:** the bit test, the marking store and the absence of releases cost less than Swift's
counts. One cost is extra: a share that ends at run time, before the collector sees it, still costs one copy.

## Follow-ups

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

- **276.1** Agree the mechanism and the open question on mutation through class fields. **Done:** the mechanism
  above, with mutation that runs unseen code trapping on the exclusive bit.
- **276.2** The buffer header bits (shared, lent, exclusive) and the single-pointer `Array`; the verifier's header
  rule.
  **Done:** `Array` is one pointer to `{ header, cap, count, elements }` (`ManagedBuffer<Int, Element>`); `[]`
  points at a static empty buffer carrying the shared bit; `append`, `a[i] = x` and element modify accesses
  (`xs[i].f = v`) store the buffer back into their place (`arrayPlace` and `structAddr(forModify:)` in
  `FunctionLowerer.swift`); a mutation copies a buffer carrying the shared or lent bit and traps on the exclusive
  bit (`EgressArrays.swift`, `rtExclusiveTrap`); Sema requires a mutable place (`isMutablePlace`), and the mutation
  analysis infers a method mutating when it mutates an array reached from `self`; array φs carry `is_base_value`,
  so the statepoint rewrite adds no duplicate base φ; the verifier allows bits 37–39 on buffers only (rule 10).
  `c-types.md` §3 describes it.
- **276.3** Marking in the lowering, including copies of unknown `T` through the value witness table. **Done:**
  SSAIR's `copyValue` at every copy site in `FunctionLowerer` (a binding, an assignment, a store, a constructor
  argument, a capture, an actor message, a return) for a value read from a holder; `MoveInference` makes the
  owned operand's last use a move. The egress marks an array inline, a struct by field, an enum by case, and a `T`
  through its VWT's mark witness, the `copy` slot (a gc-leaf call the frame table counts as reaching mark witnesses
  only); a buffer copied out of a marked one marks the buffers its elements hold. `c-types.md` §3.4 describes it;
  `tests/fixtures/cow_values` (also under collector stress with the heap verifier) and `MoveInferenceTests` test
  it. Richards runs at the speed it did before (525 ms in both, interleaved runs).
- **276.4** The lent bit. **Done:** SSAIR's `lend` and `unlend` around every call to the program's code (not a
  `__` builtin) whose argument or by-value receiver reads a reachable place (`readsReachablePlace` in
  `FunctionLowerer.swift`: a class or actor field, a field or element below one, a field of a reachable `self`, a
  field of the local struct a mutating call receives); an array is lent whole and a struct field by field, and an
  enum's or a `T`'s buffers from such a place are copied (marked) instead. `c-types.md` §3.5 describes it;
  `tests/fixtures/cow_lent` tests it, with an allocation leg pinning that lending then appending in a loop copies
  only as the buffer grows. Not yet: eliding the lend when the callee cannot reach the place (276.9).
- **276.5** The exclusive bit: the window, its end check, and the compile-time conflict error.
  - **276.5.1** `self` as an object and an offset: every path that calls a mutating value method (direct, imported,
    witness thunks, devirtualized, setters) passes the pair, and the method rebuilds `self` from it; a reference
    stored through `self` takes the range-tested barrier on the object (closes 249).
    **Done:** a mutating struct or enum method takes `(object, offset)` and rebuilds `self` with `nomu.raw.interior`
    (`mutatingSelfArguments`, `mutatingSelf` in `LLVMGenRuntime.swift`); SSAIR gives it an owner parameter after
    `self` (`selfOwner`), which a call fills with `addrOwner` or the slot itself; stores through `self` barrier on the
    owner after a heap-range test (`storeFieldMaybeOutsideHeap`). It also fixed a crash in older code: a mutating
    requirement called through `any I` received an address inside the box, which a moving collection left stale (the
    pre-276 compiler crashes on that case under collector stress).
  - **276.5.2** Mutating calls on fields and elements: Sema accepts a mutable place as the receiver; the mutation
    analysis infers a method mutating when it makes such a call on a place reached from `self`, across types; the
    lowering evaluates the arguments before the access ("Order" above).
    **Done:** Sema checks the receiver with `isMutablePlace`; `Mutation.swift` follows mutating calls on values reached
    from `self` to their type's methods, imported ones by the carried set; `lowerMutatingCall` evaluates the place's
    operands, then the arguments, then the access, and lends an argument read from the receiver's local; compiled-once
    methods take the pair too (`erasedSelfPairs`). This is [269](269-generic-language-features.md).5.
    `tests/fixtures/mutating_receivers` (also under collector stress with the heap verifier; it fails without the
    barrier through `self`), `mutating_receivers_generic` (compiled once and specialized), `mutating_let_field`.
  - **276.5.3** The window: the exclusive bit on each buffer of the receiver's path when its root is reachable (the
    276.4 rule), cleared after the call; the end check on the outermost buffer's place; marking traps on the bit.
    **Done:** SSAIR's `exclusive` and `endExclusive` around the call, on the buffers `structAddr` made unique
    (`modifyPath`); `markShared` traps on the bit. `c-types.md` §3.6 describes 276.5.1–276.5.3;
    `tests/fixtures/mutating_window_{copy,change,assign}` trap, and `mutating_receivers` reads and lends in a window.
    Not yet: eliding the window when the callee cannot reach the place (276.9).
  - **276.5.4** The compile-time conflict error. **Deferred** to land with [275](275-higher-order-functions.md)'s
    in-place mutations that take a closure (`sort(by:)`), its motivating case, where the closure's body is visible
    at the call. Until then code in a window that conflicts traps at run time. Building it on 276.9's summary now
    would be reshaped by 274, 269.1 and 275, and its errors would depend on the callee's body.
- **276.6** The collector restoring uniqueness (nursery first). **Done:** the minor (`rtMinorClaim`) and the major
  (`rtMajorSlot`, `rtMajorClaimSource`) count a shared buffer's holders in header bit 40, a root counting as two;
  the major marks a buffer carrying a bit with a compare-and-swap (`rtMajorCountShared`), every other object with
  its plain store; the verifier allows bit 40 on buffers. A first build counted roots as one holder and restored a
  buffer two locals held (`let y = x` shared one root slot). `selfhosted-gc.md` §11.11 and `c-types.md` §3.7
  describe it; `tests/fixtures/cow_restore` (under collector stress, majors only, and an allocation leg each that
  fails with the counting off) tests it. No measurable change in instructions on binary-trees or Richards. Not
  yet: large buffers (`c-types.md` §3.9).
- **276.7** `Array` shareable when its elements are (`Shareability.swift`).
  **Done:** the share rule takes an array as its element type, also as a field of a generic type (`Wrap<T>`'s
  `Array<T>`). Every crossing marks a buffer the sender keeps: fiber and task arguments, actor messages and
  construction already copied (276.3), and a `select` send case binds its value first; a channel send and a task's
  result now copy their value (the builtins that keep one, `keepingBuiltins` in `FunctionLowerer.swift`; a task's
  `join` already copied what it returns), a send to
  an actor through `any` marks in the witness thunk, and devirtualization copies the arguments of the send it makes.
  A fresh value, or a sent value's last use, moves: the specialized `Channel.send` inlines, so its copy meets the
  caller's last use. The bits were already relaxed atomic read-modify-writes, and the collector needs nothing more.
  `tests/fixtures/cow_cross` (on 1 and 4 carriers, also under collector stress with the heap verifier; without the
  new copies its channel, struct and `any` actor lines fail) and `cow_cross_not_shareable` test it. `c-types.md` §3.4 describes it.
- **276.8** The lints and the copy report.
  **Done:** both off unless asked for. The copy lint (`lint.copies`, `CopyLint.swift`) runs on SSAIR after move
  inference and warns at each array write that copies because a copy earlier in the function marked its buffer:
  a forward dataflow names each value's buffers by the root that holds them (a parameter, a call's or a write's
  result, a literal, a heap read) and the field path, follows copies, block parameters, field and payload reads
  and struct locals' stack slots, and meets a write's buffer with the marks a non-move copy made. The warning
  names the copy and what it read, a loop's copy as one on every iteration or the first time through, and a
  read-modify-write's store back; a copy inlined from another module is named by its call. A job writes its
  warnings to a `.warnings` output, so a cached build prints them again. The copy report (`NOMU_COPY_REPORT=1`,
  `runtime/cow.nomu`) counts every copy of a marked buffer by the copy's return address, from every carrier at
  once, and prints the sites when the program ends; `nomu run` and `nomu tool symbolize` name them by function,
  file and line. `tests/fixtures/cow_lint` (on and off) and `cow_copy_report` (exact counts on 1 and 4 carriers,
  and off) test them; `CopyLintTests` tests the pass. `c-types.md` §3.8 describes both and what only the report
  sees. Met on the way, outside 276: a closure whose body ends in an expression without `return`
  (`{ () -> Int in xs.count }`) type-checks and lowers to `unreachable` ([266](266-missing-return.md), now
  [279](279-single-expression-bodies.md)).
- **276.9** Eliding windows and lends by a callee summary: for each parameter, the class fields a function may reach,
  solved over the call graph (the fixed-point solver of [168](168-scc-fixpoint-engine.md), the points-to graph of
  [166](166-points-to-graph.md)) and published across modules with the escape results; it also serves 276.5.4's
  error. With it, the copy lint's view across calls: for each parameter, whether the function keeps it (stores,
  captures, sends or returns it), so a write after a call that keeps the array is reported. Performance work: after 274, 269.1 and 275, when a benchmark program opens windows.
- **276.10** Move inference through payloads and fields: a payload or field read out of a value the function owns
  and never uses again is owned, so its copy is a move. Today it counts as borrowed, so a receiver that binds a
  received array and writes it copies it once per message (`case .some(let got): var m = got; m[0] = x`), as does
  any write after a `switch` binds a payload. Performance work, with 276.9.
- **276.11** Two benchmarks no longer compile under value arrays: `benchmarks/loop_kernels` (which
  `tools/loopbench.py` runs, for 117.2 and 245) and `benchmarks/frames_loops` write through array parameters
  ("cannot assign through a subscript of an immutable array"). Each needs its arrays held where it writes them
  (a `var` it owns, or a class field), keeping each kernel's work per element the same, and its timings taken
  again. **Done:** a kernel that writes an array owns it, a `var` it fills before its timer, with its rounds
  inside it, each the original loop code; a class field would have added a store back and a barrier to each
  write. `frames_loops`' two loops run in `main`. The timings, taken again, are in
  [117](117-loop-improvements.md).2.

## Refs

[123](123-move-semantics.md) (the investigation and its no-go); `memory-model.md` §6.3; `inference.md` (uniqueness
forms 1 and 2); `c-types.md` §3; `concurrency.md` §5.
