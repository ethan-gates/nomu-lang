# Loop improvements: `for … in`, iteration, and loops that keep a bounds check

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · perf · design agreed` · **Size:** M–L ·
**Status:** 117.1 design agreed (below); 117.1.1 done, 117.1.2 next; 117.2 and 117.3 open ·
**Source:** deferred.md (frontend surface group); 117.2 from [245](245-loop-strip-mining.md)

## Phases

- **117.1 `for … in`, ranges and the iteration protocol** (below). Agreed; 117.1.1 done.
  - **117.1.1 The protocol in the prelude.** **Done.** `Iterator` and `Sequence` (the protocol below), and
    conformances: `Array` (`ArrayIterator<T>`, the array and the next index), `Range` (`start`, `end`, `Int`
    bounds; `RangeIterator`, the next value and the bound) and `Channel` (its own iterator: `next` receives, `.none`
    once the channel is closed and drained).
    - **`Array`'s declaration.** `public struct Array<T>` in the prelude stands for the builtin, as the scalars'
      structs do (`Sema.arrayDecl`): no stored fields, and conformances, bindings and extensions through the
      ordinary extension merge, the conditional form included (`extension Array: Equatable where T: Equatable`).
      `count`, `append` and the subscript stay compiler-recognized. An instance method lowers to a free function
      generic over `T` taking the array first (`Array.iterator<T>(self: [T])`, `NOIRGen.lowerArrayDecl`), so it
      specializes, compiles once and ships across modules as a generic type's static method does (the `.bir` ships
      these on their own, the declaration having no decl to carry them, `shippedTemplates`); such a method
      cannot change the array, and cannot have type parameters of its own yet. Through a bound, Monomorphize
      rewrites a call on an array to that function. A witness table names an array as an instance of the
      declaration (`Array<Int>`, `LLVMGen.conformerName`), and its thunk for an instance requirement calls the
      function at the element. Only the prelude extends `Array`: an extension's target must be in its own module.
    - **The unchecked read.** `xs.uncheckedElement(at: i)`, for the standard library only, is `xs[i]` with no
      bounds check (`NOIRExpr.uncheckedIndex` marks the index). A struct's fields are public, so `ArrayIterator`
      can be built with any index: its one test, `index.uint64 >= items.count.uint64`, is both the end test and
      the bounds check. In release, a loop over `ArrayIterator` compiles with no bounds trap.
    - **Found along the way, fixed.** An interface keeps its bare name across modules, so a module's own
      `Iterator` was silently replaced by the prelude's; it is now an error, and the 118 fixtures name theirs
      `Cursor` and `Source`. A static default inherited through a conditional conformance of an interface
      declared in the same module was lowered without the condition in force (`InterfaceModel
      .lowerInheritedStaticDefaults`).
    - **Open.** An array cannot be boxed as `any` yet (an error says so): the `any` witness tables box a named
      type's value.
    - Suite: `iteration-protocol` (two modules; debug, GC stress, release, `-erased`, `-edge`) and seven
      `iteration-protocol-error-*` cases.
  - **117.1.2 `a..<b`.** A new operator token, an operator function as `+` is (`Int`'s, in the prelude, returns a
    `Range`), between comparison and `|` in precedence, and non-associative: `0..<n - 1` is `0..<(n - 1)`.
  - **117.1.3 `for x in e { … }`.** Parsed and checked: `e` conforms to `Sequence`, and `x` is a `let` of type
    `e`'s `Element`. Lowered in the frontend to the existing `while`: `e` is evaluated once into a hidden
    iterator, each pass binds `x` from `next()` and leaves the loop on `.none`; `break` and `continue` keep
    their meaning.
  - **117.1.4 Tests and the contract.** Suite cases for arrays, ranges, channels, user conformers, `break` and
    `continue`, nested loops, a body that mutates the array it iterates, and the errors; a check that an array
    loop compiles with no bounds check.
- **117.2 Loops that keep a bounds check reload their arrays after strip mining.** A loop whose bounds check
  stays (a computed index, `a[i * n + k]`; a stride, `m += p`; an exit that depends on data) exits early to the
  trap, so its loads of an array's count and buffer pointer do not run on every path through an iteration.
  With loop polls strip-mined, the chunk loop reloads them every iteration; with no polls at all, LLVM keeps
  them in registers. On `tools/loopbench.py`: `matmul` 22%, `insertion` 20%, `sieve` 10% behind the no-poll
  build. The experiment that dropped the poll placeholder's `deopt` bundle to test LLVM's
  invariant-load peeling is void: its build ran with `--verify-cache`, which failed on the changed output and left
  the previous binary, so peeling is not ruled out (an experiment that changes codegen through the environment
  needs a fresh `NOMU_CACHE_DIR`). Leads: removing the check itself (range facts for a computed or strided index, in SSAIR or
  at the LLVM level; [148](148-ssair-optimizer-tier.md).4); marking an array object dereferenceable, so its
  count and buffer loads can be hoisted without running on every path; strip mining earlier in LLVM's
  pipeline, before the passes that keep those loads in registers. 117.1 removes the check from loops over a
  collection or range; computed indices and data-dependent exits keep it.
- **117.3 Re-measure once 117.1 lands.** Rewrite the kernel set's loops that fit `for … in`
  (`benchmarks/loop_kernels`) and run `tools/loopbench.py`: those loops should reach the no-poll speed.

## 117.1 · `for … in` (agreed)

```
for i in 0..<n { … }
for x in xs { … }
for v in ch { … }
```

- **Keyword `for`** (`in` was already reserved). One loop form joins `while`; no C-style `for`.
- **Ranges: `a..<b` only**, half-open. A closed form waits for real code to want it. `Range` holds `Int` bounds;
  a generic `Range<T>` waits for conditional conformance (118.4).
- **The protocol:** two interfaces with associated types ([118](118-associated-types.md)), as in Swift and Rust.
  `Iterator` has `type Element` and `fun next() -> Option<Element>`; `Sequence` has `type Element`,
  `type Iter: Iterator where Iter.Element == Element` and `fun iterator() -> Iter`, so generic code names a
  sequence's element `S.Element` (Swift's `Sequence.Element`, Rust's `IntoIterator::Item`), and a conformer binds
  both. A loop always goes through `Sequence`; a type that is its own iterator (a channel) returns itself from
  `iterator()`.
- **Semantics.** The sequence is evaluated once. The loop variable is a `let`. An array loop iterates the
  array's value at the loop's start: copy-on-write makes that free, and a body that mutates the same array copies
  it once, at its first mutation (as in Swift). A channel loop receives until the channel is closed and drained.

## Perf contract (decided 2026-08-19)

`for … in` is the **bounds-check-free-by-construction** iteration path (safe-by-construction,
Rust-iterator style) — so array iteration needs no bounds-check-elimination pass. The M7 BCE
loop-bound case was descoped in favor of this (`ssair.md`, BCE; `148-ssair-optimizer-tier.md` §148.4).

## Iterator design

Iteration is independent of concurrency. Compute loops must compile to the code of a hand-written loop,
which rules out running an iterator on its own fiber.

- **The protocol is pull:** a value with `next()`, as in Rust and Swift. It needs no suspension.
- **`yield`, if added, is push-style sugar:** the producer calls the loop body as a closure, as in Go's
  range-over-func, so `yield` is an ordinary call and needs no suspension either.
- **No coroutine-backed iterators and no use of the scheduler.** A coroutine costs a record, a stack and a
  switch per item. A pull adapter over a push iterator, if one is ever needed, is a separate question.
- **No async iterator split.** Functions are colorless, so `next()` may block on I/O like any other call.
- **Channels implement the protocol,** so `for x in ch` works. This is the only link to the concurrency
  surface ([channels](102-channels.md)).

## Roadmap assessment (three-head)

**One-liner pointer** — core surface; the iterator interface is a small design contract; it carries
the above perf-envelope commitment.

## Dependencies & triggers

- **Depends on:** [118](118-associated-types.md), finished first (every step). The
  interfaces live in the prelude; [stdlib-core](120-stdlib-core.md) builds on them.
- **Feeds:** the BCE descope (`148-ssair-optimizer-tier.md` §148.4).

**Re-measure:** once this lands, re-run the dense-layout benchmark against Go (`practice/gen/dense/run.py`, `practice/go/dense`; [196](196-dense-value-layout.md) 196.9) for the array scans, without a bounds check per element.

## Refs

deferred.md "Frontend surface features"; `ssair.md` (BCE); `148-ssair-optimizer-tier.md` §148.4.
