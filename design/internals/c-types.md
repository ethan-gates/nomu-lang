# C-Backed Standard-Library Types

**Status:** working draft. The home for standard-library types whose implementation currently lives in
C (the runtime floor) rather than in Nomu. These are the pieces the language needs before it can carry
its own weight — strings, collections, extra numeric primitives — built in C now and migrated into a
Nomu-written stdlib later, as the buffer/primitive substrate to express them appears. Status tags:
**Decided**, **Deferred**, **Open**.

**API scope:** no concrete syntax or keyword here is committed. `[…]` / `a[i]` array spellings, `.count`
/ `.append`, and the (other) numeric type names are illustrative until agreed. `Double`, its decimal
literal, the `%` operator, and the `.double` / `.int` conversions are settled and built (§4). What's
pinned otherwise is the *layout and runtime contract*.

**Siblings:** the value/reference split and GC category semantics live in `memory-model.md`; the moving
collector's object model lives in `memory-model.md` §3 (address spaces, box shapes) and `backend.md`
(GC backend substrate); the size/scan tables these types plug into are described in §1 below. The C
runtime floor's origin is the M4.13 split (the library tiers, §6 below). Codegen lives in `src/llvmgen/Lowering.swift`;
the runtime in `src/runtime/` (`runtime.c`, `core.c`, `runtime.h`); the GC binding in `src/gcbinding/lib.rs`.

---

## 1. The allocation + GC seam

Every heap object these types allocate goes through one of two homes, both zero-initialized:

- **The moving GC heap (Immix)** — codegen's `__nomu_gc_alloc` seam, a per-carrier TLAB bump inlined at
  each allocation site that calls `__nomu_alloc_slow` on a miss (refilled by the Nomu allocator's
  `rtTlabAlloc`). The
  object participates in collection: it is traced, relocated, and its managed fields updated.
- **Immortal memory** — non-moving, never-collected off-heap buffers a moving collector must not relocate
  (string literals in rodata). Until task 197 this was MMTk's immortal space
  (`rt_alloc_immortal`).

An object placed in the moving heap must be describable to the collector by its **header type-id** (low
32 bits of the 8-byte object header). Codegen emits per-type-id side tables the collector reads:
the managed-pointer map (`nomu_gc_typemap`), the fixed size
(`nomu_gc_typesize`), and — for variable-size objects — a kind + element stride (`nomu_gc_typekind` /
`nomu_gc_typestride`, §3.2). A C-backed type is GC-correct exactly when its heap objects carry a
stamped type-id whose tables describe their layout. — **Decided.**

---

## 2. String — **Decided (as built); collectable form Deferred**

A `String` value is `{ ptr data (addrspace 0), i64 len }` — two words, passed by value. `data` is an
**unmanaged** raw pointer, so a String value carries no GC reference and never becomes a root.

- **Literals** (`rt_str_lit`, gc-leaf) wrap static rodata — no allocation.
- **`concat` / `readLine`** now build a `small` value (15 bytes or fewer) or a collected `heap` buffer
  (task [121](../plans/tasks/121-string-utf8-model.md); `readLine` since
  [223](../plans/tasks/223-retire-the-c-floor.md).5.2). Before that they allocated immortal buffers that
  leaked.

**Deferred — the collectable form (Q6).** Making `String` a managed `{ header, len, bytes }` box was
implemented and reverted: it turns every struct/enum with a String field into a category-3 value
aggregate (values mixed with a GC pointer), which `RewriteStatepointsForGC` cannot relocate across a
statepoint ("FCA unimplemented"). The collectable String form needs the **D6 category-3 spill seam**
first (§3.4; the intended GC-object form is `memory-model.md` §3). Until then, strings use the immortal
interim above. The
variable-size buffer machinery arrays now have (§3) is the same shape a heap-boxed String buffer will
reuse.

---

## 3. Array&lt;T&gt; — **Decided (as built)**

`Array<T>` is a **value type** with copy-on-write ([276](../plans/tasks/276-copy-on-write-collections.md), after
[123](../plans/tasks/123-move-semantics.md)'s no-go on moves): assignment shares the buffer, and a mutation copies a
buffer that may be shared before it writes. A `let` array, a parameter and a `let` field are immutable; `append`
and `a[i] = x` need a mutable place (a `var`, a `var` field, or an element of one).

A **mutation** is a write to the buffer, which holds the count, the capacity and the elements:

- storing an element, `a[i] = x`, a class element's reference included (`a[i] = C(…)`);
- changing part of a value element in place, `a[i].f = v` or a mutating method called on `a[i]`;
- changing the count, `append` and `+=`.

Two writes leave the buffer alone and never copy it: one through a class element (`a[i].f = v`, or a mutating
method on it, where `a[i]` is a class), which writes the object the element points to, and assigning the variable
a new array (`a = […]`), which replaces the pointer and leaves the old buffer to its other holders.

### 3.1 Layout

An `Array` value is one managed pointer to its buffer, a `ManagedBuffer<Int, Element>` whose header field is the
count: `{ i64 header, i64 cap, i64 count, elems… }`. Element `i` sits at byte `24 + i*stride`, in `T`'s natural
representation (a reference element is one pointer; a value aggregate is stored inline). Each element type has its
own buffer type-id (`arrayBufTypeId`). `cap` is the allocated element count.

The header word's bits 37–39 are the copy-on-write bits: shared, lent and exclusive (`collect.nomu` has the whole
header layout). The heap verifier allows them only on a buffer.

The egress tags the accesses to a buffer's three header words (header, capacity, count) and to its elements with
type-based alias metadata of two types that never alias (`LLVMGen.tagArrayHeader`, `tagArrayElement`): elements start
after the header, and every index is checked against the count. LLVM then moves a count or header load past an
element store, and out of a loop that writes elements. Untagged accesses (the copy-on-write bits' atomics, `memcpy`,
the barrier calls) may alias anything (`plans/tasks/117-loop-improvements.md` 117.2.2).

Every empty array points at one static buffer, `__nomu_empty_array` (`{ header, 0, 0 }`, one per module, folded at
link), whose header carries the shared bit, so the first mutation copies it and the program never writes it. The
collector treats it as an object outside the heap.

Elements between `count` and `cap` are always zero (allocation zeroes; a copy or a grow copies only the live
prefix), so their managed offsets read null and the collector skips them.

### 3.2 GC object model (the variable-size extension)

The buffer is a variable-size GC object: its type-id is registered as **kind = array** with an element
**stride** and an element **pointer map** (the managed offsets *within one element*). The collector sizes it as
`24 + cap*stride` (reading `cap` from the object), applies the per-element map at each of the `cap` element slots,
and relocates it by size, with no array-specific copy code. A holder of an array (a local, a field, an element)
holds the buffer pointer itself, so tracing reaches the buffer directly. Validated:
`tests/fixtures/arr_gc.nomu` (an `Array<Box>` built by `append` is byte-identical under NoGC and constant Immix
evacuation).

### 3.3 Operations (codegen-lowered)

`[…]`, `a[i]`, `a.count`, `a[i] = x`, and `a.append(x)` desugar in Sema to dedicated IR (`arrayLit`,
`index`) or builtin calls (`__array_count_int` / `__arraySet` / `__arrayAppend`). SSAIR generation lowers a
mutation as a modify access on its place (`arrayPlace`, `structAddr(forModify:)` in `FunctionLowerer.swift`), and
`EgressArrays.swift` emits the operations:

- **Literal** allocates the buffer (`cap = count = n`) and stores the elements; `[]` is the static empty buffer.
- **Subscript read** emits an unsigned `idx >= count` bounds check; out of range calls **`rtBoundsTrap`** (prints and
  aborts, Swift-style; gc-leaf).
- **Mutation.** `__arraySet`, `__arrayAppend` and `__arrayUnique` take the buffer and return the one to store
  back. In a loop that writes a local array and shares it with nothing, SSAIR's `ArrayUniqueness` makes the buffer
  unique once before the loop (`__arrayUnique`, which leaves an empty buffer as it is) and turns the loop's writes
  into `__arraySetUnique`, a write with no copy-on-write test, so a loop with no other call has none; a debug build
  keeps the test there and traps on a marked buffer, which would be a compiler bug
  (`plans/tasks/117-loop-improvements.md` 117.2.1). A buffer whose header carries the shared or lent bit is first copied into a fresh unmarked buffer (exactly
  its elements for a set; for an append, its capacity, grown when full); the exclusive bit traps (`rtExclusiveTrap`). `append`
  grows 4, then 2×, when full. The allocation is a statepoint, so the old buffer is relocated across it, and the
  copy is a gc-leaf `memcpy` on relocated pointers.
- **Places.** A variable is rebound to the returned buffer; a field or an element is stored back through its
  address, barriered when the address is inside a heap object. An element modify access (`xs[i].f = v`,
  `xs[i].append(y)`) first makes the outer buffer unique and stores it back, then addresses the element in it.
- **Statepoints.** Every array value is the start of its buffer, so the φs that carry arrays are marked
  `is_base_value`, and the statepoint rewrite adds no second base φ (which a stack walk would report as a second
  root).

### 3.4 Copies mark the buffer shared

A copy shares the buffer, so it sets the shared bit and the next mutation through either holder copies.
- **Where.** SSAIR generation emits `copyValue` wherever a value holding an array, read from a holder (a variable,
  a field, an element, a global), gains a second one: a binding, an assignment, a store into a field or an element,
  a constructor or enum argument, an array literal element, a capture, an actor message, a return. An expression
  that builds its value (a call, a literal, a construction) copies nothing. A parameter is borrowed: the callee
  copies when it keeps it.
- **Moves.** `MoveInference` turns a copy into a move when the function owns the operand and never uses it again
  (`inference.md`, form 1), so `return out`, `obj.items = built` and a binding of a dead local mark nothing.
- **Marking.** An array is marked inline: a relaxed load of the header and, when the bit is clear, a relaxed
  atomic `or`, which traps first when the buffer carries the exclusive bit (§3.6). A struct is marked field by field, an enum by its active case's payload. A buffer-held `T` in a
  compiled-once body calls its VWT's mark witness (`backend.md` §4).
- **Copied buffers.** A buffer copied out of a marked one holds its elements twice, so the copy marks the buffers its
  elements hold, in an inline loop.
- **Crossing fibers.** An array is shareable when its elements are (`concurrency.md` §5), and crosses by sharing its
  buffer. Each crossing is a holder the program does not see, so it copies like any other: fiber and task arguments
  are bound and captured, an actor message's arguments and construction copy, a `select` send case binds its value,
  and a channel send and a task's result copy their value (the builtins that keep one). A send to an actor through
  `any` marks its arguments in the witness thunk, and devirtualization copies the arguments of the send it makes.
  A fresh value moves, so a sender that keeps nothing marks nothing. An inner buffer reached through a shared outer
  one is unmarked but readable from several fibers; a write to it first copies the outer buffer, which marks it, and
  every bit is set and cleared by a relaxed atomic read-modify-write, so one fiber never erases another's bit.

### 3.5 Arguments from reachable places are lent

A parameter is borrowed, so a callee that reaches the place its argument came from could change the parameter by
mutating there. An argument read from such a place (a field of a class or actor, a field or element below one, a
field of a `self` held by pointer, or a field of the local struct a mutating call receives) is lent for the call:
`lend` sets the buffer's lent bit unless it carries a copy-on-write bit already, and `unlend` after the call clears
it, only where that lend set it. A mutation through the place then copies first. Unlike a mark, a lend ends, so
`log(obj.items); obj.items.append(x)` in a loop copies only as the buffer grows. An array is lent whole and a
struct field by field; an enum or a type parameter's value from such a place is copied (marked) instead. A local,
a parameter and a field of any other local struct need no lend: closures capture by value, so no other code holds a
local. A builtin (`__…`) runs no code of the program's and lends nothing.

A `for` loop over an array chooses the same way for the array its iterator holds (`lowerLoopSequence`), with the
loop in place of the call: read from a reachable place, the array is lent until the loop ends (and before a `return`
inside it); otherwise, when the body writes nothing the array is read from, the iterator holds it with no mark, since
only the body could change it; otherwise it is copied, which marks it. A mutation after the loop then writes in
place (`plans/tasks/117-loop-improvements.md` 117.1.6).

### 3.6 Mutating calls on fields and elements

A mutating method can be called on any mutable place: a `var`, a `var` field (of a class through any binding, or of
a mutable value), or an element of a mutable array (`obj.items[i].update(x)`, `h.inner.bump()`). Sema checks the
receiver by the array mutations' rule (`isMutablePlace`), and the mutation analysis infers a method mutating when it
makes such a call on a value reached from `self`.

- **The receiver as an object and an offset.** The receiver may be an element inside a buffer or a struct inside a
  class object, which a collection can move while the method runs. A mutating struct or enum method takes it as the
  object holding it (a managed pointer) and its offset inside it (`mutatingSelfArguments` in `LLVMGenRuntime.swift`),
  and rebuilds `self` on entry as a pointer derived from the object (`nomu.raw.interior`), which the statepoint
  rewrite records with the object. A receiver in a slot is its own object at offset zero, made a managed pointer
  through an identity the rewrite takes as a base, so the collector skips it and a stack move adjusts it; a receiver
  in an `any` box is the box at the payload's offset. In SSAIR the method has a second parameter, its owner
  (`selfOwner` in `FunctionLowerer.swift`), and a call passes the receiver's address and its owner (`addrOwner`).
  Compiled-once methods take the same pair, after their leading parameters.
- **Barriers through `self`.** A store of a reference through `self` takes the barrier on the owner. The owner may be
  a slot with no header, so the barrier first tests that it lies in the Immix heap's reservation
  (`storeFieldMaybeOutsideHeap`); a large or immortal object needs no barrier, as anywhere.
- **Order.** The place's index expressions and the class references it passes through are evaluated first, in
  source order, then the arguments, then the modify access (`lowerMutatingCall`). An argument read from the
  receiver's place, or from the local it starts at, is lent (§3.5), so the access copies a buffer the argument holds
  and the argument holds still.
- **The window.** When other code can reach the place (§3.5's rule), the call writes the buffers on the receiver's
  path in place while it runs code that may reach them. Each buffer the access made unique carries the exclusive bit
  during the call (SSAIR's `exclusive` and `endExclusive`): marking it (§3.4) or mutating it (§3.3) traps
  (`rtExclusiveTrap`), while reading and lending it see its current state. After the call the outermost buffer's
  place must still hold that buffer, or the call traps: code in the window assigned the place. A path with no buffer
  (a struct field of a class) has no window.

### 3.7 The collector restores uniqueness

The mutator never clears the shared bit, so a buffer stays marked after its second holder is gone, and its next
mutation copies it. A collection counts the holders of each shared buffer it reaches and clears the mark on one that
a single field or element holds, with no root, so the next mutation writes in place (`selfhosted-gc.md` §11.11).
A root counts as two, since one root slot can stand for several variables; a buffer a local holds keeps its mark.
The minor restores young buffers and the major old ones in the heap; a large buffer, and the static empty array,
keep their marks.

### 3.8 Finding copies

Two tools name the copies a program makes, both off unless asked for
([276](../plans/tasks/276-copy-on-write-collections.md), 276.8):

- **The copy lint** (the compile setting `lint.copies`; `-c lint_copies` in the repository's configs) warns at each
  array write that copies because a copy earlier in the same function marked its buffer. The warning names the
  copy and what it read (a parameter, a field, an element, an enum payload, a value used later), says when the copy
  happens on every iteration or the first time through a loop, and names the store back of a read-modify-write
  through a field. It runs on SSAIR after inlining and move inference (`CopyLint`), so a copy that became a move is
  not reported, and a copy inlined from another module is named by the call it came from. Between the copy and the
  write a local of the function holds the buffer, which keeps the mark (§3.7), so each warning names a write that
  copies whenever it writes the buffer the copy marked. A job writes its warnings beside its object, so a build
  served from the cache prints them again.
- **The copy report** (`NOMU_COPY_REPORT=1` at run time) counts every copy of a marked buffer. The copy path calls
  `rtCopyNote` (`runtime/cow.nomu`) with the bytes copied; the runtime counts copies and bytes by the call's return
  address and prints them when the program ends, as addresses with the image's build ID, as a crash report does.
  `nomu run` and `nomu tool symbolize` name each site by function, file and line, and add up the sites of one
  line. Off, the call returns at once; it sits on the copy path, which allocates anyway.

Only the report sees a share made in another function (`cache.remember(xs); xs.append(1)`, where `remember`
stores its parameter) or on another fiber; a struct local whose address a mutating call takes; and a write
through a heap place after a copy of that place (`let old = c.items; use(old); c.items.append(x)`), which copies
unless a collection cleared the mark in between. The lint reports a function's own copy of a parameter even
where every caller inlines the function at its last use of the argument, so the copy is a move there and the
report sees none.

### 3.9 Open / Deferred

- **The lint across calls:** a per-parameter summary of whether a function keeps its parameter (stores, captures,
  sends or returns it), composed over the call graph as the escape summaries are and published in the `.nmi`, so
  the lint reports a write after a call that keeps the array (with 276.9's callee summary). — **Deferred.**
- **Moves through payloads and fields** (276.10): a payload read out of a value the function owns and never uses
  again counts as borrowed, so a receiver that binds a received array and writes it copies it once per message. —
  **Deferred** to the performance phase.
- **Restoring large buffers** (§3.7): the major would need to tell a large object from an immortal one. —
  **Deferred.**
- **The compile-time conflict error** for code a window runs (276.5.4), with
  [275](../plans/tasks/275-higher-order-functions.md)'s in-place mutations that take a closure. — **Deferred.**
- **Eliding lends and windows** by a callee summary (the callee cannot reach the place, 276.9), and lending an
  enum's or a `T`'s buffers in place of copying them. — **Deferred.**
- **Whole-aggregate element by value.** Storing aggregate-with-reference elements is fine, but reading
  a whole such element out by value (`let p = a[i]` where `p` mixes values and refs) recreates the
  category-3 FCA case (§2) and needs the same D6 spill seam. Field-wise access and reference/scalar
  elements are unaffected. — **Deferred.**

---

## 4. `Double` — **Decided** (built)

A second numeric primitive, `Double`, lowered to LLVM `f64`. Landed as a whole-pipeline change (no C
floor beyond print formatting):

- **Literal syntax.** A decimal point with a digit on both sides: `3.14`, `0.5`, `42.0`. The char after
  the dot decides: a digit makes a Double; a letter/`_` is member access (`3.foo`, `5.double`), so the
  dot is left for the parser; anything else is a bare `3.`, a lexer error (the author meant `3.0` or
  `3.<name>`). Leading dot (`.5`) and exponent (`1e9`) are not accepted. Lexer: `lexNumber`.
- **Arithmetic.** `+ - * / %` on `Double` lower to the FP opcodes (`fadd`/…/`frem`); comparisons use
  ordered `fcmp`. `%` was also added on `Int` (`srem`), same precedence as `* /`.
- **No implicit conversion.** `Int` and `Double` never mix in arithmetic — `1.0 + 2` is a type error.
  The only bridges are property-style: `i.double` widens `Int`→`Double` (`sitofp`), and `d.int` narrows
  `Double`→`Int` rounding to nearest, ties away from zero (`llvm.round` then `fptosi`). Sema desugars
  these to the `__intToDouble` / `__doubleToInt` builtins.
- **Print.** `print` on a `Double` routes to the C floor's `rt_print_double`: the fewest significant
  digits that round-trip back to the same value, always with a decimal point (`42.0`, never `42`).

Still open on numerics: `Int32` and other sized/unsigned integers (deferred — not requested yet), and
float-literal exponent syntax.

## 5. Planned C-backed items — **Open**

Not yet built; listed so the doc is the map when they land.

- **Fan-out.** An array of tasks and a loop (`concurrency.md` §8); no new grammar.

---

## 6. Library tiers (language / runtime / stdlib) — **Decided (2026-07-16)**

The build realizes a three-layer separation (positioning in `vision.md` → "Library tiers"); the C runtime floor these types live in is the middle tier, from the M4.13 split:

- **Language** — the compiler-known surface (type system, generics, interfaces, linear types, and a small named set of blessed intrinsics such as the continuation).
- **Runtime** — the mandatory floor: the GC + the M:N scheduler, both written in Nomu (MMTk and the C scheduler retired, task 197). **Always linked** — there is no runtime-less build, because Nomu declines to define reference types or heap allocation without it.
- **Standard library** — ordinary Nomu code with no compiler privilege, and **elidable**.

Two deployment shapes fall out: **language + runtime** (no batteries; minimal footprint) and **+ stdlib**. The consequence for the compiler: privileged capabilities (`park`/`unpark`, GC intrinsics) are reached only through **language/runtime intrinsics**, never handed to a stdlib function that user code couldn't itself call — that is what keeps the stdlib pure and elidable.
