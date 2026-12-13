# Higher-order function design

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** M · **Status:** design decided and committed (275.1–275.6); F4 and F6 settled under copy-on-write collections after
123's no-go. Implementation is deferred off the LXR chain until after the benchmark: it adds no test of the core
hypothesis · **Source:** split from
[123](123-move-semantics.md)'s architecture work.

## What

The design of collection pipelines: what a user writes (`xs.map { … }.filter { … }.reduce(0, +)`), what it means,
and what it costs. Design only. Implementation waits for [276](276-copy-on-write-collections.md) (copy-on-write collections, which
decide how a lazy stage holds its source) and [269](269-generic-language-features.md).1 (a method's own type
parameters).

## Why

Chained higher-order functions are among the most common code in any program, and their cost model (intermediate
collections, closure calls, early exit) decides much of the performance of ordinary code. Most of the design follows
from principles and precedent and does not depend on the ownership model, so it can be settled now. The parts that
depended on 123 (F4, F6) are settled under its outcome.

## Principles

Agreed.

1. **Source first.** A chain reads left to right from its source. Stages are methods, defined once as extension
   methods on a sequence interface (needs 269's associated types and extensions on interfaces). A pipe operator over
   free functions was the alternative.
2. **One spelling per chain.** No `.lazy` or `.eager`, and no eager and lazy variants of a stage. Code that needs
   stage-by-stage order splits the chain into statements.
3. **Fusion is guaranteed where it is expressible,** by the language's rules: no intermediate collections between
   stages within a statement for any source, and across statements for a source the chain alone uses (a range, a
   generator, a collection never used afterwards).
4. **Allocation is visible.** A chain allocates where it leaves its statement unconsumed, and its type there is
   `Array`, and in terminal operations that buffer by nature (`sorted`, grouping), which are documented as
   allocating. Explicit `.collect()` everywhere was the alternative; it would mark the most common chain shape,
   `let ys = xs.map { … }`.
5. **Closure literals cost nothing per element.** A closure literal passed to a stage is inlined: no call, no
   allocation. Stdlib stages are always specialized per closure literal, across modules too, and are exempt from
   compiling once (needs [182](182-cross-module-inlining.md)). A closure held in a function-typed value costs an
   indirect call per element.
6. **Independent of the ownership model where possible.** 123 ended without ownership annotations; F4 and F6 are
   settled under copy-on-write collections (275.6).
7. **Element-by-element order.** Each element passes through every stage before the next element starts (Rust
   iterators, Java streams, Swift's `.lazy`).
8. **Stages work on every sequence:** `Array`, the map, `Set`, `String`, ranges, generators and conforming user
   types, with no per-type copies of stages.
9. **A chain's type comes from the expression alone.** No annotation on a binding is needed, and the expected type
   never changes what a chain produces (as in [274](274-operators-as-functions.md)'s rule 2). Converting to another
   collection is written in the chain.

## Stage kinds

- **Lazy stages** return a sequence that has not run: `map`, `filter`, `compactMap`, `flatMap`, `zip`,
  `enumerated`, `prefix`, `dropFirst`. Only a chain ending in one leaves anything to materialize.
- **Terminal operations** run the chain and return a value: `reduce`, `sum`, `count`, `first`, `contains`, `min`,
  `max`, `forEach`, and a `for` loop over the chain. The value can be a collection (`reduce(into: [:]) { … }`); it is
  already built by then, from the initial value the caller wrote. A chain may continue after a terminal operation
  (`xs.filter { … }.sorted().map { … }`): the next stage starts a new chain over its result.

A terminal operation is defined by consuming the chain, whatever its result type.

## The stage set

Agreed (275.3).

- **D1 Names:** Swift's, exactly, so code reads as Swift readers and LLMs expect. Deviations only where Nomu
  differs (D4, D5, `grouped(by:)`).
- **D2 `enumerated` and `zip` yield tuples.** [109](109-tuples.md) is a prerequisite for these two stages; named
  structs would become a second spelling once tuples exist.
- **D3 Both `reduce` forms:** `reduce(0, +)` for scalars, `reduce(into: [:]) { … }` to build a collection in place.
- **D4 `sum()` and `product()`** are included, requiring an arithmetic interface from
  [274](274-operators-as-functions.md).
- **D5 No `forEach`.** A `for` loop over the chain is the one way to run it for side effects, with ordinary `return`
  and `break`.
- **D6 `reversed()` is lazy and requires a bidirectional source** (an end position and an O(1) step back, without
  integer indexes or contiguity), as [120](120-stdlib-core.md)'s interfaces define it. `String`'s character view
  and linked structures qualify; a lazy stage over a bidirectional source is itself bidirectional
  (`xs.filter { … }.reversed()`).

| name | kind | result |
|---|---|---|
| `map`, `filter`, `compactMap`, `flatMap` | lazy | sequence |
| `enumerated()`, `zip(_:)` | lazy | sequence of tuples |
| `prefix(n)`, `prefix(while:)`, `dropFirst(n)`, `drop(while:)` | lazy | sequence |
| `joined()` | lazy | sequence, one level flattened |
| `reversed()` | lazy | sequence (bidirectional sources) |
| `reduce(_:_:)`, `reduce(into:_:)` | terminal | the accumulator |
| `sum()`, `product()` | terminal | element |
| `count`, `count(where:)` | terminal | `Int` |
| `first`, `first(where:)`, `last(where:)` | terminal | `Option<Element>` |
| `contains(_:)`, `contains(where:)`, `allSatisfy(_:)` | terminal | `Bool` |
| `min()`, `max()`, `min(by:)`, `max(by:)` | terminal | `Option<Element>` |
| `firstIndex(where:)` | terminal | `Option` of the source's index |
| `sorted()`, `sorted(by:)` | terminal, buffers | `Array` |
| `grouped(by:)` | terminal, buffers | map from key to `Array` |

`grouped(by:)` puts the source first, in place of Swift's `Dictionary(grouping:by:)`. `last(where:)` runs the whole
chain unless the source is bidirectional. Later additions: `chunks`, `windows`, `scan`, `partition`, `uniqued`.

## Materialization

Agreed (275.4).

- **M1 The type at a statement's edge.** A chain whose stages all keep the element type (`filter`, `prefix`,
  `dropFirst`, `prefix(while:)`, `drop(while:)`, `reversed`) becomes the source's collection type: `set.filter { … }`
  is a `Set`, `str.filter { … }` a `String`. A chain with any other stage becomes an `Array`. The rule reads off the
  stages, so the type is visible in the chain.
- **M2 Other collections come from terminal methods in the chain:** `xs.map { … }.toSet()`. These buffer, so the
  chain stays fused up to the collection they build. Initializers taking a sequence (Swift's `Set(…)`) are ruled out:
  they read source-last.
- **M3 The finalizers:** `toArray()`, `toSet()`, `toMap(key:)` (the element is the value) and `toMap(key:value:)`.
  The key is always stated at the call:

  ```
  let byId  = users.toMap(key: { $0.id })
  let names = users.toMap(key: { $0.id }, value: { $0.name })
  ```

  No `toMap()` over key-value tuples: it is a second way to build a map, and the tuple-producing stages (`zip`,
  `enumerated`) serve iteration. It can be added later if building a map from parallel sequences proves common.
- **M4 Duplicate keys trap.** `toMap(key:merging:)` and `toMap(key:value:merging:)` take a closure that combines
  the two values, for code that expects duplicates.

## Errors

Agreed (275.5), building on [115](115-error-handling.md)'s error sets. `try` stands for 115's propagation keyword,
whose spelling is open there.

- **E1 A failing closure fails the chain.** A stage's error set is its closure's, and the first failure ends the
  fused loop, an early exit like `first(where:)`. Later elements are not processed. Errors as elements need no
  support: a closure returning an ordinary value (an `Option`, a sum type carrying a failure) passes through the
  stages like any element. Per-element handling also works inside the closure:
  `lines.compactMap { parse($0) catch .none }`.
- **E2 `try` at both sites:** inside the closure where the error arises, and on the statement where it leaves:
  `let ids = try lines.map { try parse($0) }`. As in Zig, every call that can fail is handled explicitly. A closure's
  type shows whether it can fail (failability is in the return type, `concurrency.md` §6). There is one version of
  each stage: a closure that cannot fail makes the stage unable to fail, and no `try` is written.
- **E3 Terminal operations** with closures (`reduce`, `sorted(by:)`, `toMap`'s closures) follow E1 and E2.

No `rethrows` keyword. A stage is generic over its closure's error set, which may be empty. Specialized stages get
their closure's set, as Zig's `comptime` instantiations do; code compiled once is generic over the set at run
time. This needs from 115 generic parameters over error sets, the empty set meaning "cannot fail", and one
representation for an error union in code compiled once.

## What a user writes

The target is source-first chaining with fused stages:

```
let total = orders.filter { $0.isOpen }.map { $0.amount }.reduce(0, +)
let names = users.filter { $0.isActive }.map { $0.name }
for e in entities.filter { $0.isVisible } { draw(e) }
```

Behaviors, each a separate decision:

- **U1 Source first.** The collection comes first and stages chain as methods. Python's `map(f, xs)` and Go's
  `slices` free functions read inside-out.
- **U2 Fusion.** A chain runs as one loop with no intermediate collections.
- **U3 Predictable allocation.** The places a chain allocates are visible in the source.
- **U4 Early exit.** `first`, `contains`, `prefix(3)` stop pulling elements once answered.
- **U5 Free closures.** A closure passed to a stage costs no call or allocation per element.
- **U6 Lazy values beyond a statement.** A chain bound to a name, returned or stored, and still unevaluated.
- **U7 Any source.** The same stages over `Array`, the map, `Set`, `String`, ranges, generators and user types.
- **U8 Errors.** A stage whose closure can fail propagates the error (115).
- **U9 Evaluation order.** Whether stages run element by element (lazy order) or stage by stage (eager order). It
  is visible only when closures have side effects.

## Other languages

| language | spelling | default | materialize | how stages fuse | a lazy chain over a collection still in use |
|---|---|---|---|---|---|
| Swift | `xs.map{}.filter{}` | eager | (eager) | each stage allocates; `.lazy` fuses when specialized and inlined | `.lazy` holds a copy-on-write copy of the source |
| Kotlin | `xs.map{}.filter{}` | eager | (eager) | `inline` stages remove the closure call but keep intermediate lists; `asSequence()` is lazy without inlining | sequence holds a reference |
| Rust | `xs.iter().map().filter()` | lazy | `.collect()` | one type per closure, monomorphized and inlined: reliably one loop | `Iter<'a, T>` borrows with a lifetime; mutating the source while it lives is a compile error |
| C# | `xs.Select().Where()` | lazy | `.ToList()` | one enumerator object per stage, a delegate call per element | holds a reference; mutation found at run time |
| Java | `xs.stream().map().filter()` | lazy | `.toList()` | stages form one pass at run time; the JIT may inline | holds a reference; mutation found at run time |
| C++20 | `xs \| views::transform(f)` | lazy | `ranges::to` | templates inline into one loop | a view holds a pointer; dangling is unchecked |
| D | `xs.map!f.filter!g` | lazy | `.array` | templates inline into one loop | a range holds a slice of the source |
| JavaScript | `xs.map().filter()` | eager | (eager) | each stage allocates; iterator helpers (ES2025) are lazy | iterator holds a reference |
| Elixir | `xs \|> Enum.map(f)` | eager | (eager) | `Stream` is lazy | immutable data |
| Python | `map(f, xs)` | lazy | `list(…)` | iterator per stage | iterator holds a reference |
| Go | `slices.…`, `iter.Seq` | eager | (eager) | free functions; no adapters in the standard library | — |
| Haskell | `map f . filter g` | lazy | (lazy) | rewrite-rule fusion, optimizer-dependent | immutable data |
| Julia | `f.(g.(xs))` | eager | (eager) | broadcast dots fuse by syntax, guaranteed | — |

What the survey shows:

- **Source-first chaining** is the common spelling: methods (Swift, Rust, Kotlin, C#, Java, D, JavaScript) or a
  pipe (Elixir, C++).
- **Eager or lazy default.** Eager-default languages opt into laziness (`.lazy`, `asSequence`, `Stream`);
  lazy-default languages materialize explicitly (`collect`, `ToList`). Neither gives fusion with no marker.
- **Reliable fusion** comes from static stage types plus specialization and inlining (Rust, C++, D, specialized
  Swift). Run-time pipelines (C#, Java, Kotlin sequences) avoid intermediates but pay a dispatch per element.
  Julia is the precedent for fusion guaranteed by syntax.
- **Laziness over a collection still in use** needs one of: lifetimes (Rust), copy-on-write (Swift), a run-time
  modification check (C#, Java), or nothing (C++, which can dangle).
- **Closure cost** is solved by inlining stages (Kotlin `inline`), non-escaping closures (Swift), or a type per
  closure (Rust).

## Language features

- **F1 Methods with their own type parameters** (`map<U>`): [269](269-generic-language-features.md).1 (a method's own type parameters).
- **F2 A sequence interface with associated types** (`Element`, `Iterator`): 269 and [120](120-stdlib-core.md).
- **F3 Specialized, inlined stages and closures.** A stage compiled once with the closure behind a pointer cannot
  fuse. Stdlib stages are specialized per closure and inlinable across modules
  ([182](182-cross-module-inlining.md), [268](268-compiled-once-performance.md)).
- **F4 A representation for a lazy stage:** an iterator that holds its source as a copy-on-write value, lent
  within a statement (275.6).
- **F5 A materialization rule:** implicit (a chain becomes an `Array` where it leaves its statement) or explicit
  (`.collect()`).
- **F6 Closures that capture borrows:** moot, since the language has no borrows (275.6).
- **F7 Error propagation through stages** (115): a failing closure ends the chain with the error.
- **F8 Generators** (`yields`), for custom traversals with early exit. Optional.

## Behaviors to features

| behavior | features | notes |
|---|---|---|
| U1 source first | trailing closures (built), F1 | syntax alone |
| U2 fusion | F3 with F4 | F4 alone avoids intermediates; F3 makes it one tight loop |
| U3 predictable allocation | F5 | implicit: allocation at the statement edge; explicit: at `.collect()` |
| U4 early exit | F4 | eager evaluation runs every stage in full |
| U5 free closures | F3, F6 | non-escaping closures need no allocation |
| U6 lazy beyond a statement | F4 | holds for every source |
| U7 any source | F2 | |
| U8 errors | F7 | |
| U9 evaluation order | F4 | lazy order follows from F4; eager order with fusion needs closures proven free of side effects |

## Options for the user model

- **(a) Eager semantics, fusion as an optimization** (Swift's default, Kotlin). Familiar. Fusion only where the
  compiler proves closures free of side effects, so U2 depends on the optimizer, and early exit (U4) needs `.lazy`.
- **(b) Lazy by default, explicit materialization** (Rust, C#, Java). Allocation visible at `.collect()`. Each chain
  that produces a collection carries `.collect()`.
- **(c) Lazy within a statement, materialized at its edge.** Reads like (a): `let names = users.map { … }` is an
  `Array`, as Swift and Kotlin readers expect. Fusion and early exit are guaranteed inside a statement, as Julia's
  broadcast is. Evaluation is in lazy order (U9). U6 holds for every source (275.6).
- **(d) Eager default with `.lazy` opt-in** (Swift). Two spellings of every chain.

**Agreed:** (c). It gives the chains in "What a user writes" with no extra markers, guarantees fusion and
early exit, matches the eager reading most code is written against. F4 and F6 are settled in 275.6, under copy-on-write
collections.

## Steps

- **275.1** Principles: **done**, eight agreed.
- **275.2** User model: **done**, (c).
- **275.3** The stage set and names: **done** (D1–D6 and the table above).
- **275.4** Materialization: **done** (M1–M4).
- **275.5** Errors through stages: **done** (E1–E3).
- **275.6** The parts that depended on [123](123-move-semantics.md): **done.** 123 ended in a no-go, which removes
  options (a) and (b) of F4.
  - **F4 is (c):** a lazy stage holds its source as a copy-on-write value
    ([276](276-copy-on-write-collections.md)). Within a statement the source is lent, so a closure in the chain that
    mutates the source copies it and the chain iterates the value as it was; the lend is elided where the inlined
    closures cannot reach the source. Across statements the stage is an ordinary holder.
  - **F6 is moot:** with no borrows, stage closures capture as all closures do (`concurrency.md` §6), and closure
    literals passed to stages are inlined (principle 5).

Implementation is a separate task, after 276 and 269.1. The compile-time conflict error for code an in-place mutation
runs while it writes the buffer ([276](276-copy-on-write-collections.md).5.4) lands with it.

## Refs

[123](123-move-semantics.md) (its no-go); [276](276-copy-on-write-collections.md); [269](269-generic-language-features.md); [120](120-stdlib-core.md) (sequence and
iterator interfaces); [117](117-loop-improvements.md) (`for … in`); [182](182-cross-module-inlining.md);
[268](268-compiled-once-performance.md); [115](115-error-handling.md); `concurrency.md` §6 (closures).
