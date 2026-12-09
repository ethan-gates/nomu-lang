# Move semantics: values move, copies are explicit

**Avenue:** Usability + Risk (memory model) · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** XL ·
**Status:** **closed: no-go** (123.5). Ownership annotations are rejected for their cost in complexity;
collections become copy-on-write values instead ([276](276-copy-on-write-collections.md)). 123.3 and 123.4 stay as
the record · **Source:** the copy-model discussion that grew out of
[274](274-operators-as-functions.md)'s compound assignment; it set out to replace the earlier copy-on-write plan, which
[276](276-copy-on-write-collections.md) now carries.

## Decision (123.5): no-go

Nomu keeps its rule against memory annotations. Collections become copy-on-write values, as in Swift, with
uniqueness from header bits and the collector in place of a reference count
([276](276-copy-on-write-collections.md)). `vision.md` is unchanged.

**Why.** Every part of the architecture reached into another system: copyability kinds and conventions in
function types (A3, A4, X11), projections and `yield` (A5, A7), escape markers and capture rules for closures
(A6), witness slots and bounds in generics (A8, X10), crossing by move (A9), and pairs, barrier tests, clearing on
moves and header bits in the collector (A10, X1–X9). 123.4 found nothing unsound, but each answer added machinery,
and the whole ran against inferring memory behavior. The comparison with Swift showed its ownership features
answer ARC's costs, unsafe pointers and the transfer of mutable objects, which Nomu's collector and concurrency
rules avoid; two of its reasons carry over and are handled elsewhere: unique resources
([101](101-defer-linear-types.md)) and mutation through computed properties (276's follow-ups).

**What goes with it:** `copy struct`, `.clone()` and the synthesized `Cloneable` (A3), along with the rest of
123.3. A deep-copy interface for classes, if wanted, is a separate stdlib question. The sections below are the
investigation's record.

## Current direction

The investigation is considering relaxing Nomu's rule against memory annotations (`vision.md`: "no borrow checker,
lifetimes, or ownership annotations"). The rule stands until the investigation confirms otherwise; `vision.md` is
unchanged.

**Why.** 123.1 found that ownership inference stays invisible only while it decides performance: when it fails, the
program runs slower. Once ownership decides whether a program compiles (moves, borrows, exclusivity), every gap in
inference becomes an error the author must steer, and steering needs information in the source. Inferred borrows for
`let` reached that point at calls with an unknown target, where a write effect must be in the type (Rust's `&mut`);
Mojo reached it with written argument conventions and `^`. Allowing annotations is expected to buy:

1. **Ownership soundness:** single owners and exclusive mutation checked statically, with no inference gaps turned
   into false errors.
2. **Explicit copies:** every large copy written in the source. Swift is adding this after the fact (`consume`,
   `~Copyable`, `borrowing`/`consuming`); Nomu can start with it.
3. **A low cost for the authors who matter:** code written and iterated on by LLMs, where annotations at function
   boundaries also serve local reasoning. Unconfirmed; part of the investigation.

**Not committed.** The architecture is evaluated as a whole at 123.4, including whether its cost is worth paying
at all; decisions within 123.3 are agreed for the purpose of that evaluation.

**Outcome.** A high-level architecture that meets every goal in `CLAUDE.md` (performance beyond Go and Swift,
simple memory and concurrency, the expressive type system, inference wherever it suffices) with ownership
annotations where inference cannot carry the meaning. It names what is annotated and what is inferred, the copy
model, and how classes, collections, generics, closures and concurrency fit. Syntax comes after the architecture is
agreed.

## What

Values move. Nothing is copied implicitly, and nothing aliases:

- assignment and every other transfer moves a value; using it afterward is a compile error;
- a second, independent value comes only from an explicit `.clone()`;
- a type that owns nothing (`Int`, a struct of scalars) copies bit for bit, where a copy and a move look the same;
- a type that owns a buffer moves: the collections (`Array`, the map, `Set`, `String`'s buffer) and every struct or
  enum holding one.

This replaces today's reference `Array` (`c-types.md` §3) and Swift's copy-on-write, which the docs named as the
end state. It is also the move half of [101](101-defer-linear-types.md)'s linear types: a linear type is a moving
type that must be consumed exactly once, so 101 builds on these rules.

## Why

Every buffer has exactly one owner at all times, so uniqueness holds by construction:

- every mutation happens in place, with no copy-on-write check and no fallback copy;
- sending a collection to another fiber or task moves it there without a copy; today a mutable collection
  cannot cross at all;
- the end of the owner's life is the end of the buffer's, which serves stack placement and lets a buffer be
  freed or reused at that point (Perceus's reuse);
- a buffer cannot change behind the compiler's back, which helps bounds-check removal and hoisting.

Copy-on-write needs to know whether a buffer is shared. Swift gets that from ARC, paid on every copy, pass and
scope exit. Nomu's tracing collector keeps no count, and LXR's deferred counts cannot answer it at the moment of a
mutation. References avoid that cost but leave aliasing, which limits optimization and invites defensive copies.

## Open questions

1. **Which types move.** The rule that sorts types into bitwise-copyable and move-only, and how it is inferred for a
   struct or enum from its fields, as shareability is.
2. **Use after a move.** The diagnostic, and how far the compiler moves on a last use without the author writing
   anything.
3. **Parameters borrow.** A parameter lends read-only by default; a callee that keeps its argument (stores,
   captures or returns it) takes ownership. Inferred, and part of the exported contract like the inferred
   mutating bit. This is what separates the design from Hylo's per-parameter conventions (`vision.md`).
4. **Exclusive access.** `xs.append(contentsOf: xs)` mutates and borrows one value at once: rejected, or reordered
   into a copy the author writes.
5. **Collections inside classes.** A class is shared, so `obj.items` can change through another reference while a
   borrow of it is live. A static rule, a run-time check (Swift's exclusivity checks on class properties), or a
   narrower borrow.
6. **Generics.** A `T` may be move-only: a bound for copyable `T`, and element reads (`let e = xs[i]`) that copy or
   borrow instead of moving out. Swift's `~Copyable` is the precedent for the cost.
7. **Closures and patterns.** An escaping closure takes its captures by move; a `match` binding moves a payload
   out or borrows it.
8. **`String`.** It is an immutable value today. Whether a mutable `String` follows the same rules, and what
   happens to the planned `StringBuilder` (121).
9. **The collector.** What moves and single owners let the collector skip: barriers on a uniquely owned buffer,
   early frees, and the LXR interaction (127).

## 123.1 Compatibility with Nomu's core

Moves are adopted only if they keep every commitment below. This section is the check, done before any syntax is
agreed. Each commitment gets a risk, what would break it, and how to find out.

| commitment (`vision.md`, `CLAUDE.md`) | risk | what would break it |
|---|---|---|
| Memory invisible; "no borrow checker, lifetimes, or ownership annotations"; no fighting the compiler about memory | high | use-after-move errors are ownership made visible; they must be rare and their fixes obvious (`.clone()`), or this commitment fails |
| Generics checked once against bounds, compiled once or specialized | high | compiled-once code cannot know whether `T` copies; if most generic signatures need a copyable bound, that is an annotation on the common case |
| Classes hold collections freely (`obj.items.append(x)`) | high | a borrow of a class's field can be invalidated through another reference; if a static rule rejects common loops, or run-time exclusivity checks land on hot paths, it fails |
| Inferred contracts (mutating bit, shareability) | medium | an inferred consuming bit adds a second contract a body change can flip |
| Swift-like closures that capture freely | medium | an escaping closure capturing a moving value takes it; capture of a mutated `var` needs a rule |
| Colorless concurrency, the shareability rule | low | moves strengthen it: a moved collection can cross without a copy |
| The collector (GenImmix now, LXR later) | low | single owners only add facts the collector can use |

### Inferred borrows for `let`

The idea: `let v = s.items` borrows `s.items` when `v` is only read and nothing changes `s.items` while `v` is in
use; otherwise it would have to move or copy. The binding kinds stay `let` and `var`. The risks:

1. **It is borrow checking.** Deciding "nothing changes `s.items` while `v` is in use" means computing `v`'s live
   range and checking every access to `s` inside it (Rust's non-lexical lifetimes). Done silently it costs nothing;
   its failure is an error naming two places, "cannot change `s` while `v` borrows it". Every fallback is visible:
   copying is implicit and ruled out, and moving makes `s.items` unusable. This is the row "memory invisible" fails
   on if conflicts are common.
2. **Action at a distance.** Whether the `let` line is legal depends on later code: returning `v`, storing it,
   capturing it in an escaping closure or sending it each needs ownership. Through Q3's inferred parameters it also
   depends on other functions: a callee that starts keeping its argument turns a caller's borrowed `let` into an
   error, with no change in either signature.
3. **Borrows must be second-class.** A borrow put inside a struct, an array or an enum payload makes that value
   carry a lifetime, which is Rust's `Struct<'a>`. To keep lifetimes out of the language, a borrow may never be
   stored, returned or captured by an escaping closure. Hylo and Swift's `borrowing` parameters work this way, and
   second-class values have a literature of their own (Osvald et al., OOPSLA 2016). Every such use is an error.
4. **A class's field can change behind the borrow.** `let items = obj.items` followed by any call that can reach
   `obj` through another reference. The collector keeps the old buffer alive, so memory stays safe; the borrow would
   observe the change, which breaks value semantics. Swift checks this at run time on class properties (exclusivity
   checks). The choices are the same run-time check, a static rule that rejects such borrows across calls, or no
   borrows from class fields, which makes `let items = obj.items` an error in common code.
5. **Field sensitivity.** `s.other = 1` while `v` borrows `s.items` is harmless; `s = t` or `s.items.append(x)` is a
   conflict. The analysis must track fields, or it rejects harmless code.
6. **Escaping closures become a contract.** Whether a closure parameter escapes decides whether it may capture a
   borrow. Today escape is an optimization fact; this makes it part of a function's checked, exported contract
   (Swift spells it `@escaping`).
7. **Generic code.** A compiled-once body does not know whether `T` moves, so `let x = xs[i]` must borrow, and
   returning `x` is an error unless `T` is known to copy. This is the generics row again.
8. **Moving stacks.** A borrow of a local value is an address into the frame. Stacks move (`stack_move`), so every
   borrow must be a possibly-stack pointer the frame table records (194's contract already requires this).

**Risk 4 under a static rule.** The rule: a borrow of a class's field (a `let` or a `for` loop over it) may not stay
live across a call that may write that field. "May write" comes from per-function summaries inferred like the
mutating bit, at field granularity (`Node.children`), with no per-instance alias analysis. What it rejects:

- **Mutating a collection while looping over it**, directly or through a call: removing items during iteration,
  `for e in world.entities { e.update(world) }` where an update spawns entities. Swift allows this by iterating a
  copy-on-write snapshot, Java throws at run time, Rust rejects it. Here the fix is an explicit `.clone()`, a loop by
  index, or a queue of changes applied after the loop.
- **Calls whose target is unknown:** a stored closure (`for l in self.listeners { l() }`, event dispatch), an
  `any I` method, a requirement called from compiled-once generic code, or a function in another module without a
  summary. These must be assumed to write anything, so every borrow of a class's field live across them is rejected.
  This is likely the largest group, and nearly all of it is false positives.
- **Another instance of the same class:** `for c in node.children { c.rebuild() }` where `rebuild` writes some node's
  `children`. Summaries name the field, not the instance, so recursive structures and graph code conflict with
  themselves.

What it allows, which Rust's borrow checker does not: calling a method on `self` that writes other fields while a
field is borrowed (`for e in self.items { self.total += e.cost }`, or a helper method writing `self.log`). Rust
treats such a method as borrowing all of `self`; that is its most common borrow complaint.

Summaries also become an exported contract: a library function that starts writing a field turns callers' borrows
into errors with no signature change.

**Where inference stops.** Rust's static answer comes from `&` versus `&mut`: a shared reference cannot write, so a
call through `Fn` or a `&self` trait method is known not to. The inferred equivalent is a write effect on every
function, closure type and interface requirement. It is inferable for direct calls and closure literals. It is not
inferable for a value whose type the author wrote (`var listeners: Array<() -> Void>`) or a requirement implemented in
another module: the effect must be in the type, so it is either written (ruled out) or assumed to be "writes
anything", which leaves group 2. Rust does not solve this case statically either: an object shared and mutated from
several places is `Rc<RefCell<T>>`, checked at run time. Nomu's classes are that case.

**Options for class-field borrows.**
- **(a) Static only:** inferred write effects, with "writes anything" at unknown calls; group 2 is compile errors.
- **(b) Static where visible, run-time check at unknown calls:** the borrow sets a flag on the field's buffer, and a
  write while it is set traps. Only real conflicts trap, so group 2's false positives disappear; a real conflict is
  found at run time instead of compile time. Classes are fiber-local unless deeply immutable, so the flag needs no
  atomics.
- **(c) Run-time checks on every class-field borrow,** Swift's exclusivity enforcement. Simplest, with a cost at every
  such borrow.

**What keeps `let`/`var` sufficient.** Only `let` and `var` are needed when borrows are second-class (3), `let`
borrows by inference, and mutation goes through full paths (`s.items.append(x)`, never through a binding). A
function that would mutate its caller's value (an `inout` parameter) is written `xs = f(xs)`: with moves, passing
in and returning out copies nothing. Hylo needed `inout` and `sink` bindings beyond `let`/`var`; Nomu would infer
`sink` (Q3) and replace `inout` with move-in, move-out. The cost of staying at two binding kinds is that risks 1, 2
and 4 surface as errors instead of being chosen by the author.

**Measuring it.** 123.2 counts `let` bindings from a field or another binding by outcome: only read with no
conflict (silent borrow), conflict, needs ownership, and source in a class field; for class fields, the conflicting call split into the
three groups under "Risk 4 under a static rule" (same collection, unknown target, same class).

**Kill criteria.** Moves are dropped, and collections stay references with explicit `.clone()`, if any of these hold:
- the corpus measurement (123.2) shows use-after-move or field-move errors at a rate a programmer would meet
  routinely, with fixes that are more than an added `.clone()`;
- ordinary generic code needs a copyability bound on most signatures;
- collections inside classes need run-time exclusivity checks on common paths, or a static rule rejects common
  loops over a class's collection.

**The fallback keeps every commitment.** References with explicit copies show no ownership at all; their cost is
aliasing (fewer optimizations, defensive copies). The study compares against it, so a failed study leaves a known
design in place.

## 123.2 Corpus measurement

Before any syntax: a sema pass in report mode, with no change to what compiles, that classifies every transfer of a
value whose type would move under Q1's structural rule, over the suite's fixtures, the stdlib and the runtime, and the
benchmark programs. It counts:
- uses after a move, split by whether `.clone()` alone fixes them;
- field moves (`let`/`var` from a field), split by whether the binding is only read;
- borrows of a class's field live across a call that could reach the same object;
- generic functions that use a `T` value twice;
- `let` bindings from a field or another binding, by the outcomes in "Inferred borrows for `let`".

The counts per thousand lines decide the high-risk rows above.

## 123.3 Architecture with ownership annotations

Annotations are allowed at function signatures; the questions are how much they carry and what stays inferred.
Agreed: the core model (A) and values inside classes (i). The rest is open.

### The core model

- **(A) Parameter conventions, borrows only as conventions** — **agreed** (Hylo's mutable value semantics). A parameter is
  borrowed read-only (the default), `inout` (borrowed exclusively), or `sink` (ownership taken). A borrow is never the
  type of a value: it exists only as a parameter convention, which is part of a function's type. No lifetimes
  anywhere; every borrow begins and ends within one call. Access in place to part of a value goes through
  projections: an accessor that yields its storage to the caller for one expression (`dict[key].append(x)`), then
  resumes (Hylo's subscripts, Swift's `_read`/`_modify`). Gives up values that hold a borrow: stored views, slices of
  mutable collections, iterators kept beyond a statement.
- **(B) Conventions plus references with origins** (Mojo). Parameters are `read`, `mut` or `owned`, with a transfer
  operator. References can be returned and stored; each carries the origin it points into, and types that hold
  references take an origin parameter. Values live until their last use, and a live reference extends that. Adds
  stored views and lazy iterators as ordinary types; costs origins in the signatures and types that hold borrows,
  and conflict errors across a whole function body.
- **(C) Swift's direction.** Copy-on-write values stay, with `borrowing`, `consuming` and `inout` as optimizations,
  `consume`, and opt-in non-copyable types. Copies of ordinary collections stay implicit, which fails goal 2 under
  "Current direction".

[275](275-higher-order-functions.md) settles chains under either (A) or (B): a chain is lazy within its statement,
so (A) covers it. What (A) gives up there is a lazy chain over a borrowed collection kept beyond a statement (bound,
returned or stored); it becomes an `Array` at the statement's edge instead.

### Values inside classes

Classes are shared, collected references, so a class's field can change through another reference while a borrow of
it is live. Conventions settle unknown calls for values (an interface requirement declares whether it mutates
`self`), but any code holding the object can write the field.

- **(i) Run-time exclusivity checks on class fields** (Swift) — **agreed**. A borrow of a class's field sets a
  per-field flag for the length of the call, and a conflicting access traps, naming the field and both accesses.
  Classes are fiber-local unless deeply immutable, so the flag is a plain bit with no atomics. Under (A) a borrow
  lasts one call, so the check is removed where the compiler sees the call's body and it cannot reach the object
  (`append`, `sort`); it stays only around calls with unknown targets (stored closures, `any I`, other modules whose
  summaries may reach the object), and can be hoisted out of loops. A trap marks a real bug: the field observed
  while it is being mutated.
- **(ii) No in-place borrows of class fields:** move the value out and back, or copy it.
- **(iii) Class fields holding values are read-only after construction.**

### The remaining parts

Each gets options and a recommendation once the core model is chosen.

- **A3 Copyability** — **agreed**, below.
- **A4 Conventions** — **agreed**, below.
- **A5 Projections** — **agreed**, below.
- **A6 Escaping closures** — **agreed**, below; settles [275](275-higher-order-functions.md)'s F6.
- **A7 Local bindings of projections** — **agreed**, below.
- **A8 Generics** — **agreed**, below.
- **A9 Concurrency** — **agreed**, below.
- **A10 The collector** — **agreed**, below.

### A3 Copyability

Goals:
- **G1** An implicit copy copies a value's own bytes: no allocation, no pointers followed, a cost read off the type's
  size.
- **G2** An implicit copy never creates shared mutable state between two values; sharing is what classes are for.
- **G3** Every deeper copy is written: `.clone()`.
- **G4** A type's kind is predictable from its declaration.

Agreed:
- **`struct` and `enum` move.** Assignment, `sink` arguments and storing move the value; a later use is an error,
  fixed by `.clone()`. Moving is the default because it is the simple form.
- **`copy struct` and `copy enum` copy implicitly.** Checked at the declaration: the type holds only `copy` types,
  class references and immutable buffers (`String`), and fits the size cap (about four machine words). `copy` is
  contextual, a keyword only directly before `struct` or `enum`, so `copy` stays usable as a name.
  The built-in numbers and `Bool` are `copy struct`s in the prelude.
- **Why a declaration, and not an interface.** Interfaces share behavior; how a type is copied on assignment is
  memory behavior, which belongs to the kind of declaration, as `struct` versus `class` already does. Rust's `Copy`,
  Mojo's `ImplicitlyCopyable` and Swift's `BitwiseCopyable` tie it to conformance instead.
- **Why not inferred from structure.** A large struct of scalars would copy implicitly, and adding a field would
  change a type's kind without its declaration saying so. A declared kind that is outgrown is an error at the
  declaration; the use sites that relied on implicit copies then need `.clone()`, a refactor every design has when a
  type becomes costly to copy.
- **Generic types:** `copy enum Option<T>` copies implicitly when `T` does, and needs `.clone()` otherwise.
- **Generic code** duplicates a `T` with `.clone()` under a `T: Cloneable` bound, or borrows it (A8).
- **Tuples** ([109](109-tuples.md)) copy implicitly when every component does.
- **`Cloneable`** is an ordinary interface promising `fun clone() -> Self`, the explicit duplicate. A type declares
  it and the compiler synthesizes the body, as for `Equatable` and `Hashable`; the compiler never inserts calls to
  it. `copy` (free, on assignment, on declarations) and `clone` (explicit, may allocate, at call sites) are
  separate words, as Rust's `Copy` and `Clone` are. Non-copyable types (101's linear types) do not conform.

The spelling can change later with a front-end-only change; the behavior is what is agreed. Considered: `scalar`,
`bits`, `plain`, `primitive`, `value` and others as one-token kinds; enums inferred from their
payloads; all value types inferred from structure with a size cap.

### A4 Conventions

Agreed; spellings are placeholders until the syntax step.

- **C1 Three parameter conventions:** borrow (read-only for the call), `inout` (exclusive mutable access for the
  call), and `sink` (the callee takes ownership). No `set`/`out` convention: ordinary returns cover it, and
  initializers are their own construct whose `self` starts uninitialized (Swift's `init`). For a `copy` type every
  convention looks the same to the caller. `sink`'s spelling is open (`take`, `consuming`, `owned`).
- **C2 Borrow is the default.**
- **C3 Call sites:** `inout` is marked at the call (`f(&xs)`), so mutation is visible where it happens. `sink` is
  unmarked: the argument moves, and a later use is an error suggesting `.clone()`.
- **C4 `self`'s convention is declared on every method** (Swift's `mutating`, Hylo's `inout self`), replacing the
  inferred mutating bit. Methods are function boundaries, and a declared convention cannot change without the
  signature changing.

### A5 Projections

Agreed; spellings are placeholders until the syntax step. A projection lends a value's storage to the caller for one
expression, then resumes. Stored fields need none: the compiler lends their address directly.

- **P1 Subscripts and computed properties can project.**
- **P2 The convention is on the result.** No convention is an ordinary owned return; a borrow or `inout` result
  makes the member a projection, whose body yields:

  ```
  subscript(i: Int) -> Element { return storage[i].clone() }    // owned result
  subscript(i: Int) -> borrow Element { yield storage[i] }      // lends read-only
  subscript(i: Int) -> inout Element { yield &storage[i] }      // lends mutably
  var first: inout Element { yield &storage[0] }
  ```

  An `inout` projection also serves reads when its body type-checks with `self` borrowed (it changes nothing
  outside the yield); otherwise a separate borrow form is required. Swift's `get`/`set` with synthesized
  in-place mutation is ruled out: it copies out and writes back, a hidden copy.
- **P3 No `sink` projection.** Ordinary methods (`remove(key)`, `removeLast()`) cover it; it can be added later.
- **P4 Exclusivity:** the base is exclusively borrowed for an `inout` projection, statically for local values and
  by the run-time check for class fields, as for an `inout` argument.
- **P5 Code after `yield` always runs,** on the error path too. Errors are values, so this is code emitted on both
  exits of the caller's expression: the scope-exit lowering `defer` ([101](101-defer-linear-types.md)) also needs.
  Neither depends on the other; whichever is built first builds most of `defer`'s internals, without its syntax.
- **Lowering:** an inlinable accessor becomes a plain address (fields, array elements, most stdlib subscripts);
  otherwise a one-shot coroutine with its state in the caller's frame. A lent pointer may point into a fiber stack,
  so the frame table records it, as for a borrowed argument.
- **Scope:** one yield. Generators ([275](275-higher-order-functions.md)'s F8) are separate; the map's subscript for
  absent keys (Swift's `dict[key, default:]`) is stdlib design in [120](120-stdlib-core.md).

### A6 Escaping closures

Agreed; spellings are placeholders until the syntax step.

- **D1 Function-typed parameters are non-escaping by default;** a marker on the parameter allows escape (Swift's
  `@escaping`). A non-escaping closure runs within the call, so it can capture borrows and needs no allocation; the
  stages in [275](275-higher-order-functions.md) take non-escaping closures.
- **D2 Function-typed values outside parameters always escape:** fields, variables, collection elements. The marker
  appears only on parameters.
- **D3 Escaping closures capture by move.** A `struct` or `enum` moves into the closure's environment and is
  unusable in the function afterwards. A `copy` type is copied, and the function may not change the variable after
  the capture (Java's "effectively final" rule), so the two never diverge silently. Shared mutable state between a
  function and an escaping closure is written with a class. A box shared by both, as Swift does, was ruled out: two
  places observing one mutable value is a class's behavior.
- **Inside the closure,** captured values are its own state and may change across calls. Closures are reference
  types, so references to one closure share that state; re-entry while mutating it is covered by the class-field
  run-time check (i).
- **Non-escaping closures capture by reference** into the frame, checked statically, and see live variables.
- **D4 An escaping closure may not capture a borrowed parameter;** the borrow ends with the call.
- **Diagnostics** name the capture and offer the fixes that apply: capture a `.clone()`, hold the state in a class,
  take the parameter `sink`, or make the closure parameter non-escaping where the callee allows it.

### A7 Local bindings of projections

Agreed. `let e = xs[i]` or `let n = user.profile` binds the projection itself, held open across statements.

- **A read projection bound with `let` stays open until the binding's last use.** Then it closes and the accessor's
  code after `yield` runs, as Mojo destroys values at their last use. The base (`xs`, `user`) stays borrowed until
  then: writing to it in between is an error naming both lines, fixed by moving the write or binding a `.clone()`.
  For a class field, the run-time flag (i) is held for that stretch.
- **Mutable projections stay expression-scoped:** `xs[i].append(x)`, or `&xs[i]` passed to an `inout` parameter.
  Binding one would need a binding kind beyond `let` and `var`.
- **Borrows still never leave the function,** so no lifetimes appear in signatures; the cost is borrow checking
  within a function body.
- For fields and array elements (plain addresses, nothing after `yield`) last use only sets how long the base is
  borrowed. For an accessor with code after `yield`, last use sets when that code runs, and a later use of the
  binding moves it; such code is rare in read accessors.

Considered: expression scope only (every binding of a moving value needs `.clone()`), and closing at the end of the
block (predictable timing, more conflicts: Rust moved from lexical scopes to last use because of them).

### A8 Generics

Agreed.

- **Element reads** (`let e = xs[i]`) bind a read projection (A7) in generic code too, with no copy; 123.1's generics
  risk row is resolved by it.
- **G1 No kind bound for `copy` types.** Generic code that duplicates a `T` writes `.clone()`; the kind stays a
  property of declarations alone. A bound can be added later if numeric generic code needs it.
- **G2 Cloning in generic code needs `T: Cloneable`,** an ordinary behavior bound. Nothing is implicit; a
  non-copyable type does not conform, so no opt-out form is needed.
- **Code compiled once** moves a `T` as a copy of its bytes at the size its descriptor gives, borrows it by address,
  and clones it through the `Cloneable` witness. Interface requirements declare `self`'s convention (C4).
- **Generic types** copy implicitly as far as their type arguments allow (A3).

### A9 Concurrency

Agreed. Values never alias, so a value crosses to another fiber by moving there or as a clone; only class references
are ever shared.

**S1 What may cross** (spawn, a channel send, an actor message, a task's result): a value whose reachable class
references are all shareable. The check stays structural and unannotated (`concurrency.md` §5,
`Shareability.swift`); what changes is that values and owned buffers count by their contents.

| type | crosses when |
|---|---|
| built-in scalars | always (copied) |
| `copy struct`, `copy enum` | every class reference inside crosses |
| `String` | always (immutable buffer) |
| `struct`, `enum` | every field crosses (moved with it) |
| `Array<T>`, map, `Set` | the element, key and value types cross (the buffer moves) |
| tuples, generic instances | every component or argument crosses |
| class | deeply immutable: every field `let` and every field type crosses; under (A) a `let` field cannot be mutated in place, so `let items: Array<Int>` qualifies |
| class with a `var` field | never: shared mutable state |
| actor and channel handles, named functions | always |
| closure | every capture crosses and the closure does not mutate its captured state (closures are references, A6) |
| raw pointer | always; its contract is the unsafe surface's ([125](125-unsafe-raw-memory.md)) |
| a borrowed parameter or `let`-bound projection | never: a crossing takes `sink`; the error suggests `sink` or `.clone()` |
| `any I`, a type parameter | by the `shared` marker (S3) |
| recursive `indirect enum` | its payloads cross (its boxes are owned) |

Today `Array` is never shareable (`Shareability.swift`'s default case), so a task cannot return one and an actor
requirement cannot take one; S1 removes that gap. Later extension: unique class references (Pony's `iso`) would let a
mutable object cross when it has one reference.

**S2 Crossing operations take their argument `sink`:** channel `send`, actor message arguments, and spawn (an escaping
closure, so captures move, A6). `send(xs)` moves `xs` with no copy; a later use is an error suggesting `.clone()`.

**S3 `shared` stays as designed** in `concurrency.md` §5: structural for concrete types, inferred for visible bodies,
and explicit only where dynamic dispatch hides the body (interface requirements), then recorded in the `.nmi`. Removing
it further was optional and is not pursued. Renaming it (most values crossing are sent, not shared) is a spelling
question for the syntax step.

**S4 Scoped tasks borrowing** (child tasks joined before the parent's call returns, borrowing its values read-only,
as Rust's scoped threads) is deferred: additive, and it fits A6's non-escaping closures. Open a task for it when
structured-concurrency APIs are designed.

### A10 The collector

Agreed. None of it changes the language.

- **K1 A buffer is freed when its owner dies,** for values held in frames: values never alias, so the owner's death
  is the buffer's. The free goes to the allocator (a large-object free, a reusable Immix line, or under LXR a count
  reaching zero). An optimization with no semantic effect, part of the collector work ([127](127-lxr-collector.md));
  buffers inside class objects die with the object.
- **K2 Reuse in place** (Perceus): a consumed value's buffer taken over by a new value, such as a
  [275](275-higher-order-functions.md) chain over a source never used again. A candidate pending a study of peak
  memory and allocation counts: a reused buffer keeps its size, so a small result (`filter` keeping 1%) would hold a
  large buffer. It needs a rule (reuse only when the result fills most of the buffer) before adoption.
- **K3 Interior pointers across safepoints.** `let`-bound projections and `inout` arguments hold addresses inside heap
  buffers (`&xs[i]`) across collections; a moving collector relocates them with their base (statepoints' base and
  derived pairs), and the frame table ([194](194-gc-frame-metadata.md)) records both.
- **K4 The exclusivity flags (i) live in the object header:** bits 37–63 are unused today (type id in the low 32,
  the verifier's mark at 32, forwarded at 33, the collector's mark at 34–35, the barrier's log bit at 36). One bit
  per borrowable field, so borrowing `obj.items` does not trap on `obj.count`, with a side word for classes that
  outgrow the header. The heap verifier's header rule (`gcverify.nomu`) must allow them. The bit budget is shared
  with LXR's metadata (127).

Why (A) with (i): annotations stay at signatures, references never enter types, and the collector keeps classes
simple. (B) stays the fallback if views kept beyond a statement prove common; 123.2 can count them, and the
borrows of class fields that keep their check.

## 123.4 Existential risks

Before the go or no-go: does the architecture (123.3) hit a problem in the runtime, the collector, concurrency or
generics that would force removing a core part of Nomu? Each risk gets why it could be fatal, candidate
resolutions, and how to confirm (analysis, or a spike).

### Statepoints and frames

- **X1 Interior pointers across stops, through calls** — **resolved by analysis: not existential.** Borrowed and
  `inout` parameters, and A7's `let` projections, are addresses inside heap buffers and class objects (`&xs[i]`,
  `&obj.items`). Today I12 bans interior pointers across stops; 246.2 lifted it for `RawPtr` by recording (base,
  derived) pairs, which needs the base in the same function. A callee receiving `inout xs[i]` would see only the
  derived address.

  **Resolution: a borrow passed by address is a pair, (base, address).** The callee rebuilds the address as a
  derived pointer of the base parameter on entry, through the marker 246.2 built (`nomu.raw.interior(base, offset)`,
  offset the address minus the base); from then on it is an ordinary tracked derived pointer. Everything below it
  reuses built and tested machinery:
  - **Tracking and recording:** `TrackFrameAddresses.cpp` keeps everything derived from the marker tracked (GEPs,
    PHIs, selects), and the statepoint rewrite records (base, derived) pairs. A callee that borrows a field of its
    borrowed value derives from the same base; one that passes the borrow on passes the pair.
  - **The collector:** the walker roots the base only; after a moving collection the derived pointer is rebuilt from
    the base's new address (`rtRootsFixDerived`), in every frame on the stack, so the caller's copy and the callee's
    are both right.
  - **Stack bases:** a borrowed local's base is a stack address, which the collector leaves alone and the stack copier
    adjusts like any recorded word (246.2's small-string case, tested under stack moves). One representation covers
    heap and stack borrows, so a callee need not know which it received.
  - **Merges:** a borrow whose base differs by path selects the base before the marker, as 246.2 settled for
    `bytePointer`.
  - **What the pair also serves:** the exclusivity flag (i) lives in the base object's header, and a write through
    the address takes its generational barrier on the base (X5). Both need the base anyway.
  - **Where the address cannot go stale:** while `xs[i]` is borrowed, `xs` cannot be mutated (statically, or by the
    flag), so its buffer is not replaced by a growth; only the collector moves it, which the pair handles.
  - **Cost:** one extra word per borrow passed by address. A read-only borrow of a small value with no identity can
    be passed by value instead, since the caller cannot change it during the call, which leaves the pair to `inout`
    and to large or address-dependent borrows. 246.2 measured tracked derived pointers within noise on its benchmarks.

  Rejected: finding an object from an interior address (Go's spans, .NET's brick tables) needs new collector
  metadata in a moving heap; pinning while borrowed adds a set and clear per borrow and fragments evacuation;
  forbidding stops during interior borrows rules out most callees. Swift passes `inout` as one pointer because its
  heap does not move.
- **X2 Stack addresses passed to calls that can stop** — **resolved by analysis: not existential.** Borrowing a
  local passes a fiber-stack address, and stacks move (104). The frame contract already has this class:
  possibly-stack addresses a frame received (S2 in `frames-contract.md`: a by-reference `self`, a struct-return
  pointer, an erased generic's buffer, a promoted object passed down). R5 requires each to be in a named location,
  marked as an address, and read back after the stop; the copier adjusts any marked word that falls in the old
  stack's range, so a callee need not know whether the address is on a stack. A borrowed parameter is one more S2
  value, and under X1 its pair (base, address) is two of them; the copier adjusts both, and the collector leaves a
  stack base alone (246.2).
  - **G1** (no pointer into a fiber's stack is stored outside it) becomes a language guarantee instead of an escape
    analysis result: borrows are never stored (second-class), escaping closures cannot capture them (A6 D4), and
    they cannot cross fibers (A9).
  - **G2** (code Nomu does not own holds no stack address across a stop) is unchanged: a borrow passed to foreign
    code lasts one call that cannot stop.
  - **Cost:** every borrow passed by address is a marked value, spilled and reloaded at each stop it spans, as a heap
    reference is. Read-only borrows of small values passed by value (X1) are not addresses and add nothing.
- **X3 Projection lowering** — **resolved by analysis: not existential.** Three lowerings:
  - **LLVM coroutines** (Swift's `yield_once`): rejected. `CoroSplit` runs inside `default<O3>`, before the statepoint
    rewrite, which runs last (`LLVMBridge.swift`); values live across the yield move into the coroutine's frame
    buffer, which is memory the rewrite does not track. Making it sound needs a new kind of described frame.
  - **Inline only:** sound, but code compiled once and calls through an interface cannot inline.
  - **A continuation, chosen.** A projection is lowered as a function that takes the caller's use as a
    non-escaping closure: `pre; let r = body(&storage[i]); post; return r`. It uses only calls and closures, so
    everything is covered by what exists: the closure's environment is frame addresses (X2), the lent address is
    a pair (X1), and each frame's stops are recorded as usual.

  How the cases lower:
  - **An accessor that can be inlined** (fields, array elements, most stdlib subscripts) becomes a plain address,
    with no closure.
  - **A known accessor with nothing after `yield`** returns the lent address as a pair, as an internal ABI; the
    language never sees it.
  - **Everything else** (code after `yield`, calls through an interface, code compiled once) takes the
    continuation. Errors leave through it naturally: the closure returns its error, the accessor runs its code after
    the yield, and the caller propagates it, which is P5.
  - **A7's `let` projections held across statements** make the continuation the statements from the binding to the
    last use. Control flow leaving that range (a `return`, a `break`, an error, or a last use on one branch only)
    leaves the closure with an exit code that the caller dispatches on after the accessor returns: a compiler-internal
    transform, as Kotlin's inline lambdas and Smalltalk's non-local returns use. It applies only to accessors with
    code after `yield` reached through an interface or compiled-once code.
  - **Generators** ([275](275-higher-order-functions.md)'s F8) reuse the same lowering with the closure called once
    per element.

  **Cost:** zero where accessor and use inline together (LLVM inlines the closure into the accessor when both are
  visible); one indirect call where they cannot, the same order as Swift's coroutine call.

### Collector soundness

- **X4 Freeing at the owner's death** — **resolved by analysis: not existential.** Without K1, every checker bug
  is memory-safe: the pair (X1) roots the base, so a borrow that outlives its owner, a use after a move, or an
  exclusivity violation that replaces a buffer reads a live old buffer, which is a logic error. K1 would turn those
  bugs into memory corruption. K1 has no language effect, so it can be narrowed or dropped at any time.
  - **What K1 reclaims today:** Immix frees whole lines and allocates by bump pointer, so freeing a small buffer
    between collections returns nothing; the large-object space frees pages. Under GenImmix, K1 is for large
    buffers, where the footprint gain is. Under LXR it is a count reaching zero (127), which inherits LXR's handling
    of concurrent marking.
  - **Collector metadata:** a large object is never in the remembered set (its log bit stays clear), and the
    large-object list is walked only while the world is stopped, so unlinking one from mutator code under the
    space's lock is safe. A small object can sit in a mod-buffer, which is one more reason small buffers wait for
    LXR.
  - **Rule: every free is confirmed by a check independent of the borrow checker,** run on the IR. The buffer's
    pointer and every pointer derived from it (the base relation the statepoint rewrite already computes) are dead
    after the free, and the pointer left the frame only as a `sink` argument or a return, which hand ownership on.
    The caller of a `sink` call checks the same deadness after the call. An address that leaves tracking (stored to
    memory, or converted to an integer by unsafe code) counts as an escape. Where the check fails, the buffer is
    left to the collector. A checker bug then costs a missed free, unless the IR check has a matching bug: the same
    trust stack promotion (176) already takes.
  - **A per-function verifier** checks that a borrowed parameter's address is never stored outside the frame or
    returned, so G1 and A6's D4 are checked twice.
  - **A checking mode** for the test suite: K1 marks the object freed (a header bit) instead of releasing it, and the
    collector traps when its trace or the derived-pointer fix-up reaches a marked object. Run with collections forced
    often, it tests the IR check against every program in the suite. It belongs with the heap verifier.
- **X5 Write barriers through interior addresses** — **resolved by analysis: not existential.** A store of a
  reference through an `inout` borrow or projection needs the generational barrier, which is object-remembering
  under GenImmix: it tests the log bit in the object's header. X1's pair supplies the object, as `addrOwner` does for
  the direct store that 251 fixed. One case needs care: a borrowed stack local's base is a stack address with no
  header, and the barrier would read the struct's first word as one.
  - **Range test, chosen:** a store through a borrow whose provenance the code cannot see tests the base against the
    heap's range before the header, the test 262.5.5 removed from the general barrier. Code that knows the
    provenance (most specialized and inlined code) emits the plain barrier or none.
  - **A null base for stack borrows:** one compare, but X1 and X2 rely on the stack base to rebuild and adjust the
    derived address, so the walker and copier would need a second case.
  - **Remembering at the call site:** unsound. A minor collection in the callee resets the log bits, so a later store
    of a newly allocated object would go unremembered.

  Large objects keep the log bit clear and are scanned every minor, so they need nothing. Under LXR the barrier logs
  the field in side metadata keyed by the slot's address, so the base is unneeded and only the range test stays.
  This subsumes [249](249-barrier-through-mutating-self.md): an `inout` call on a class's struct field passes the
  class object as the base.
- **X6 Moved-from slots** — **resolved by analysis: not existential.** A moved-out SSA value drops out of the stack
  maps by liveness. Three places keep stale bits visible to the collector: frame slots recorded across stops
  (`TrackFrameAddresses`), erased generic buffers registered as typed roots, and a buffer's vacated elements (a
  buffer is scanned to its capacity). Without K1 the stale word only retains memory, and a moving collection updates
  it like any other. With K1 it would point at a freed buffer, and the collector would trace it.
  **Rule: a move out of one of those places clears it** (a store; in compiled-once code, the VWT's `move` zeroes the
  source unless the type is trivial), as Java's `ArrayList` clears a removed slot. It is required where K1 applies
  and worth having everywhere for footprint. X4's IR check counts a slot that still holds the pointer as live, so a
  missed clear costs a missed free.

### Concurrency soundness

- **X7 A sent buffer and fiber-local heaps** — **resolved by analysis: not existential.** No fiber-local allocation
  exists today; it is a future placement choice (`inference.md`, 176, 179). When it lands, anything reachable from
  a value crossing fibers must be in the shared heap: allocated there by placement inference (the transfer fact), or
  promoted at the send. 123 makes this easier. A moving struct's buffers have one owner, and the send consumes it
  (S2), so promoting them needs no other reference updated, where today's shared copy-on-write buffers can be
  reached from anywhere in the sender. The hard case is unchanged by 123: a shareable (immutable) class instance
  reachable from the sent value and from the sender's other data, which needs allocation in the shared heap or
  forwarding. That belongs to the placement work.
- **X8 Borrows across suspension** — **resolved by analysis: not existential.** A fiber can stop at any call or loop
  iteration (preemption, `concurrency.md` §1), parks, and resumes on another carrier. While it is stopped, its
  borrows are unreachable by other code:
  - **A borrowed local:** another fiber cannot reach a fiber's stack (G1, now a language guarantee); the stack can
    move, which X2 covers.
  - **A class field (flag set):** a class with mutable state is not shareable, so it cannot cross fibers, and
    globals hold no classes (`modules.md`). An actor's mutable objects are reached only by its handlers, which run
    one at a time; a handler parked holding a borrow keeps the next one from starting (non-reentrant).
  - **Shared runtime buffers** (channels, tasks, mailboxes): values move in and out; no API may project a borrow into
    one. Shareable classes are deeply immutable, so a read projection into one is a read of data no one writes.
  - **No unwinding** (`concurrency.md` §7, a fault ends the process), so every flag is cleared on the way out; P5
    covers errors.

  One API needs revisiting under explicit copies: `Task.join()` "can repeat and can come from several fibers, each
  getting a copy" (`concurrency.md` §8). Options: `join()` requires `T: Cloneable` for repeats; it consumes the task; or it projects
  a read borrow of the completed result, which is immutable after completion. Decide in 123.6.
- **X9 The non-atomic exclusivity flag** — **resolved by analysis: not existential.** The flag is sound when no two
  carriers touch an object's flags at once, and when each fiber that does sees the last writer's updates:
  - **Fiber-local objects:** one fiber reaches them (X8). A fiber that moves carriers does so through a
    lock-coupled park and the scheduler's queues, which order everything before it.
  - **Actor state:** successive handlers run on different mailbox fibers, ordered by the mailbox's
    compare-and-swap and its lock-free queue. The mailbox's scheduling word is in the mailbox object (offset 24),
    away from the actor's header.
  - **Stack-promoted objects** have headers; the copier moves them with the stack.

  The flags share the header word with the mark bits and the log bit, so a non-atomic update is sound only if no
  other carrier writes that word while the mutator runs. True today: the barrier's compare-and-swap runs on the
  owning fiber, and the collector writes headers only while the world is stopped. **This becomes a constraint on
  LXR (127):** concurrent marking and counting keep their state in side metadata, as LXR's design does, or the
  flags move to their own word.

### Generics

- **X10 Borrows and projections in code compiled once** — **resolved by analysis: not existential.** Compiled-once
  code already passes a `T` by address, to a caller's buffer (`backend.md`), so a borrow is the same plus X1's base.
  - **Moves:** the VWT's `move`, which clears the source (X6). **Clones:** `T: Cloneable`'s witness (A8). **Sizes:**
    from the dictionary, as today; an address does not depend on the size.
  - **Element reads** become a pair into the array's buffer, where today they copy into a buffer of their own:
    cheaper, and required, since copying a moving `T` would make two owners.
  - **Writes** through an element's address take the barrier on its base, as an erased element store does today.
  - **Projection requirements** get two witness slots: one returning the pair, filled when the implementation has
    nothing after `yield`; and the continuation (X3), always filled. The caller uses the first when it is present.
    An element read through an interface then costs one indirect call, as now.
  - **The pair closes an open item in `backend.md`:** conformance thunks take a heap payload while the erased path
    passes a stack buffer; a thunk taking (base, address) accepts both.
- **X11 Conventions in function types** — **resolved by analysis: not existential.** A convention adapts in the
  directions where the adapter needs no copy:
  | Wanted | Given | Adapter |
  |---|---|---|
  | `sink` | borrow | lend the owned value as a borrow, then drop it |
  | `inout` | borrow | lend the mutable value as a borrow |
  | `sink` | `inout` | lend the owned value mutably, then drop it |
  | borrow | `sink` | a copy: implicit for `copy` types, otherwise rejected with `.clone()` suggested |
  | borrow or `sink` | `inout` (other than above) | rejected |
  | non-escaping | escaping | none (a restriction) |

  The same table matches a conformance's method (including `self`) to its requirement, and a function value to a
  parameter's function type. Borrow and `sink` use the same representation for a given type (by value when small,
  the pair otherwise), so the first and third rows need no thunk; the others reuse the conformance thunks that
  exist. A borrow-reading projection requirement accepts an `inout` form that reads (P2).

  **Closure kinds.** Rust's `Fn`, `FnMut` and `FnOnce` exist because a closure's own convention varies. Nomu avoids
  them: a closure's body may not move out of its captures, so every closure can be called more than once; a
  non-escaping closure's captures are checked statically at the call that receives it (Swift's rule, so
  `xs.forEach { xs.append($0) }` is rejected); an escaping closure's environment is a heap object, and mutating its
  captures takes the class-field flag (i). The cost: a closure that sends a captured buffer once needs an `Optional`
  it takes from, or `.clone()`. `fiber` and `task` take no closures (`concurrency.md` §8), which removes the common case. A one-shot
  closure type stays an additive option; 123.2 can count the need.
- **X12 Specialization versus compiled once** — **resolved by analysis: not existential.** Every A-rule is checked
  on the generic body against its bounds before specialization (`generics.md` §4), so it holds for every
  instantiation; specialization changes only representation:
  - **A3:** a `copy` type argument leaves a moved-from source valid, but the checked body never reads it again.
  - **A4:** a small borrow passes by value in specialized code and by address in compiled-once code; neither
    side can tell, since a borrowed value cannot change during the call.
  - **A5, A7:** inlined to an address when specialized; the witness slots and the exit-code transform (X3) when
    compiled once.
  - **A6, A8, A9:** the same representation in both.
  - **A10:** K1 runs only where the type is known; compiled-once code leaves buffers to the collector (the VWT's
    `destroy` could carry it later).
  - **Flags (i):** elided where the callee's body is visible, which compiled-once code sees less often. It costs
    performance only, and 268 measures it.

  One rule follows from by-value borrows: an accessor that yields an address inside `self` takes `self` by address,
  or the pair it returns would point into its own finished frame.

**Ranking.** X1–X12 are resolved by analysis; none is existential. What they add to 123.6 and other tasks:
- **The collector:** the IR check and verifier for K1 (X4); the range-tested barrier (X5); clearing on moves (X6).
- **The header bits:** the verifier's header rule (K4); header writes by the owning fiber or under a stop, a
  constraint on 127 (X9).
- **Generics:** projection witnesses with two slots (X10); the adaptation table (X11); accessors taking `self` by
  address (X12).
- **Concurrency:** `Task.join()` under explicit copies (X8); fiber-local heaps follow the placement work (X7).

## Provisional design: questions 1–3

Drafted ahead of 123.1 and 123.2 for the annotation-free approach; none of it is agreed. 123.3 replaces it where
they differ (Q3's inferred consuming parameters become conventions under A4).

### Q1. Which types move

Classes stay references: copying a class reference shares the object, which is what a class is for (identity,
`memory-model.md` §1). A struct holding a class reference copies that reference. "No aliasing" applies to values.

A buffer that can never change cannot be observed through a second holder, so sharing it is a copy. Today's
`String` is such a type; it moves only if it gains mutation (question 8).

- **(a) Inferred from structure, as shareability is.** A type moves when it holds, at any depth, a mutable owned
  buffer or a linear value; otherwise it copies bit for bit. No annotation. Adding an array field to a struct makes
  it move, which changes what its users may write without a signature change (the inferred mutating bit has the
  same property).
- **(b) Declared.** Types copy unless marked as moving (Swift's `~Copyable`), or move unless marked as copyable
  (Rust's `Copy`, Mojo's `Copyable`). The contract is visible; every such type carries an annotation.

### Q2. Moves and use after a move

Rust's rules, minus drop flags (the collector reclaims memory, so nothing needs to run on a maybe-moved value):

- assignment, passing an owned argument, returning, capturing in an escaping closure and sending all move;
- a later use is an error with a `.clone()` fix-it at the move;
- a value moved on some paths counts as moved after the paths join; reassigning a moved `var` makes it usable
  again.

The open part is moving a field out of a larger value:

- **(a) No partial moves.** `let xs = s.items` is an error; the author writes `s.items.clone()`, or replaces the field
  with an empty one and keeps the old (a `take` method on the collection).
- **(b) Partial moves out of a local value**, as Rust allows: `s` is then unusable as a whole until the field is
  reassigned. Out of a class field, always (a), since the object is shared.

### Q3. Parameters

A parameter lends the argument by default, read-only, so `f(xs); xs.count` works.

- **(a) Inferred.** A parameter is consuming when the body keeps the value (stores, returns, captures it in an
  escaping closure or sends it); otherwise it borrows. A caller that uses the argument after a consuming call writes
  `.clone()`. Part of the exported contract, like the inferred mutating bit: a body change can flip it. No annotation,
  in keeping with the core hypothesis.
- **(b) Always borrowed.** A callee that keeps a value calls `.clone()` itself. The simplest contract, but it copies
  where the caller could have given the value up.
- **(c) Declared.** `consuming` on the parameter (Swift's `consuming`, Mojo's `owned`). Visible, and the
  per-parameter annotation `vision.md` rejected in Hylo.

### Recommendation

Q1 (a): no annotations, matching shareability and the mutating bit. Q2 (a): one rule for locals and fields;
partial moves can be added later. Q3 (a): the annotation-free form; the contract-change concern is the one the
mutating bit already carries, and `.nmi` files record both.

## Steps

- **123.1** Compatibility study: the table and kill criteria above, with precedent (Rust, Mojo, Swift's
  `~Copyable`, Hylo, Lobster's inferred ownership) for each high-risk row. Its finding so far leads to the current
  direction.
- **123.2** Corpus measurement: dropped with the no-go.
- **123.3** Architecture with ownership annotations allowed: **done** (A1–A10, the section above), agreed for the
  purpose of 123.4.
  Higher-order functions are designed separately in [275](275-higher-order-functions.md); its lazy-stage
  representation and closures that capture borrows depend on this step.
- **123.4** Existential risks: **done.** X1–X12 (section above) resolved by analysis; none is existential.
- **123.5** Go or no-go: **done, no-go** (Decision, above). Collections copy on write
  ([276](276-copy-on-write-collections.md)).
- **123.6** Detailed design and syntax: dropped with the no-go.

## Refs

`memory-model.md` §1, §2, §5.4, §6.3; `c-types.md` §3; `concurrency.md` §5; `inference.md` (uniqueness forms 1
and 2); `vision.md` (the Hylo evaluation); [121](121-string-utf8-model.md); [127](127-lxr-collector.md);
[274](274-operators-as-functions.md); [101](101-defer-linear-types.md).
