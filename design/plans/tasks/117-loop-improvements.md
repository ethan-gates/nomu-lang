# Loop improvements: `for … in`, iteration, and loops that keep a bounds check

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · perf · design agreed` · **Size:** M–L ·
**Status:** 117.1 done (117.1.5 moved to [182](182-cross-module-inlining.md), done there); 117.2 done (117.2.4 folded into 117.2.5); 117.3 done; 117.4 done (117.4.1 and 117.4.3 by known-constructor threading, 117.4.2 by [285](285-scalar-aggregates.md), 117.4.4 no barrier on a frame address). **Done** ·
**Source:** deferred.md (frontend surface group); 117.2 from [245](245-loop-strip-mining.md)

## Phases

- **117.1 `for … in`, ranges and the iteration protocol** (below). **Done**; 117.1.5 moved to 182.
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
  - **117.1.2 `a..<b`.** **Done.** A new operator token, an operator function as `+` is (`Int`'s, in the prelude,
    returns a `Range`), between comparison and `|` in precedence, and non-associative: `0..<n - 1` is `0..<(n - 1)`.
    - **Token.** `..<` lexes as one token, after a number too (`0..<n`). `..` and `...` are errors that name the
      half-open form, read as `..<` for recovery; a second `..<` in a row is an error.
    - **Resolution.** `..<` has no machine operation, so on two scalars it calls their declarations' operator
      functions (`OperatorCalls.candidates`): `Int`'s, the one scalar with a `..<`. Any other type defines its own
      (`static fun ..<`), and an interface can require one (its word is `range`). The expected type does not flow
      into the operands.
    - Suite: `range-operator` (two modules; debug, release) and seven `range-operator-error-*` cases; lexer and
      parser unit tests (`testRangeToken`, `testRangeOperator`).
  - **117.1.3 `for x in e { … }`.** **Done.** Parsed and checked: `e` conforms to `Sequence`, and `x` is a `let` of
    type `e`'s `Element`. Lowered in the frontend to the existing `while`: `e` is evaluated once into a hidden
    iterator, each pass binds `x` from `next()` and leaves the loop on `.none`; `break` and `continue` keep
    their meaning.
    - **Lowering.** `ForLoops.lower` binds `e` to a hidden `let` and its iterator to a hidden `var`, then lowers
      `while true { switch $it.next() { case .some(let x): body; case .none: break } }` as written (`loops.md`,
      "`for … in`"). A `switch` is no target of `break` or `continue`, so both reach the `while`. A sequence may be
      a type parameter or associated type bound by `Sequence`, or an `any Sequence<…>` or `some Sequence`. One that
      does not conform is reported, and the body is still checked with the loop variable of no known type.
    - **The iterators' step wraps.** `ArrayIterator` and `RangeIterator` step with `&+`: past the end test the index
      is below the count (or `current` below `end`), so `+= 1` kept an overflow check on every pass for nothing. An
      array loop in release is now the compare, the load and the step.
    - Suite: `for-in` (two modules; debug, GC stress, release, `-erased`, `-edge`) and six `for-in-error-*`
      cases; unit tests for the keyword, the parse and its recovery, and the `let` loop variable.
  - **117.1.4 Tests and the contract.** **Done.** Suite cases for arrays, ranges, channels, user conformers, `break`
    and `continue`, nested loops, a body that mutates the array it iterates, and the errors (`for-in`,
    `for-in-error-*`, 117.1.3; `for-in-cow-body`, 117.1.6); a check that an array loop compiles with no bounds check.
    - **The check.** `for-in-contract`, built optimized: loops over arrays of `Int`, `Double`, a struct and a type
      parameter, nested loops and an early `return`, in a module that indexes no array and adds with `&+`; its
      object references neither `rtBoundsTrap` nor `rtOverflowTrap` (`object_references`), so the loops, the
      inlined `ArrayIterator.next` included, keep no bounds check and no overflow check. `for-in-contract-control`
      shows an index read and a `+` keep theirs. That an array loop leaves its array unshared is `for-in-cow`'s
      (117.1.6).
  - **117.1.5 Range loops compile to a counting loop in an importing module.** **Moved to
    [182](182-cross-module-inlining.md).** `Int`'s `..<`, `Range.iterator` and `RangeIterator.next` are non-generic
    prelude functions, and nothing inlines a non-generic function across modules, so a range loop in a program's
    module calls `next` on every pass: 500 million passes of `t = t &* 31 &+ i` take 0.91 s with `for i in 0..<n`
    and 0.39 s with the `while` it stands for (release). An array loop is unaffected: `ArrayIterator<T>` is generic,
    so it specializes, and inlines, in the module that uses it.
    - **Decided: Swift's route.** The loop stays the iterator protocol, and 182 makes small non-generic bodies
      inline across modules in optimized builds; debug builds keep the calls, as Swift's and Rust's do. Range
      iteration stays defined once, in the prelude.
    - **Weighed and set aside.** The loop lowering writing a counting loop for a `Range` (Kotlin's `for (i in
      a..b)`, C#'s `foreach` over an array): fast in every mode, but the range's iteration written twice, and only
      `for` over a `Range` helped. A generic `Range<T>` (Rust's `Range<Idx>`), whose iterator would specialize like
      `ArrayIterator`: a change to the library's surface. A class of functions inlined even in debug builds
      (Swift's `@_transparent`, Rust's `#[inline(always)]`): a marker, or a rule in the compiler, for debug speed
      alone.
  - **117.1.6 An array loop leaves its array unshared.** **Done.** The iterator held a copy of the array, and making
    it set the buffer's shared bit ([276](276-copy-on-write-collections.md)), which nothing clears while a local
    holds the buffer, so the first mutation after the loop copied the whole array: `for x in xs { … }` then
    `xs.append(t)`, repeated five times, made five copies, where an index loop made none. A mutation is a write to
    the buffer (`c-types.md` §3).
    - **The choice, per loop at compile time** (as a call chooses for its arguments, `c-types.md` §3.5), for a
      sequence the loop's code names as an array:

      | The array is read from | The loop's iterator |
      |---|---|
      | a `let`, a parameter, or a `var` local (or a field of a local struct) the body does not write | holds it with no mark (a borrow) |
      | a place other code can reach: a field of a class or actor, or of `self` in a mutating method | lends it: the lent bit, set if clear, cleared after the loop and before each `return` inside it |
      | a local the body writes | copies it, which marks it shared, as before |

      Swift has the same semantics (the iterator's reference ends with the loop), and its optimizer the same borrow
      where it proves the array unchanged; Rust's `for x in &xs` is the borrow, with a mutation in the body an
      error instead of a copy.
    - **How.** `ForLoops` builds an array's iterator itself, `ArrayIterator(items: __loopSequence(e, bodyWrites),
      index: 0)`, with `__loopSequenceEnd()` after the loop; `FunctionLowerer.lowerLoopSequence` lends, borrows or
      copies (`readsReachablePlace`, as for a call's arguments), and a `return` inside the loop ends its lends.
      `bodyWrites` is a test by name on the body: an assignment to a place that overlaps the array's (one path a
      prefix of the other, any index matching any index, so `bag.n` leaves `bag.items` alone), or a method call on
      one, but for the array's own methods that leave it unchanged (`NOIRGen.arrayMutators`). The borrow is safe
      because only the body could change the array, and a move out of it in the body is a last use, after which the
      loop never reads again.
    - **Still marking.** A generic `S` that is an array, an array inside a struct the loop iterates by its own
      iterator, and a user sequence holding arrays. An element that is itself an array is marked when read, the
      loop variable included, so `for row in grid { … }` then `grid[0].append(x)` copies `grid[0]` once; an index
      loop reading `grid[i].count` does the same, so this is the cost of reading an element that holds arrays
      ([276](276-copy-on-write-collections.md)), and loops add none. With [276](276-copy-on-write-collections.md).9's callee
      summaries, a loop over a field whose body's calls cannot reach it could borrow instead of lend.
    - **Found along the way, fixed.** A join nothing reaches, where every branch of an `if` or `switch` returned or
      broke, still branched to the enclosing join or loop header, so a variable read after it had no value there
      ("use of undefined variable"): nested `if`s that all return, and `for x in xs { return x + k }` then
      `return k`. Such a join now ends in `unreachable` (`FunctionLowerer.branch(to:)`).
    - Suite: `for-in-cow` (no copy after loops over a local, a parameter, a local struct's field, a class's field
      with a `return` inside, nested loops, an actor's field; debug, release, GC stress, one and four carriers),
      `for-in-cow-body` (a body that mutates its array copies once and the loop sees the old elements; exact
      counts), `branches-all-leave`; `for-in` adds a generic array loop compiled once and a body moving its array
      out.
- **117.2 Loops that keep a bounds check reload their arrays after strip mining.** **Done** (117.2.1–117.2.6). A loop whose bounds check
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
  - **Measured again,** after the kernel set was ported to value arrays ([276](276-copy-on-write-collections.md).11).
    Release, one carrier, median of 7:

    | kernel | 245, strip-mined | now | no loop polls, now |
    |---|---|---|---|
    | sieve | 72.2 ms | 73.6 | −14.7% |
    | matmul | 50.6 | 99.9 | −0.7% |
    | sum | 16.1 | 75.5 | −26.4% |
    | count | 16.0 | 129.7 | −10.6% |
    | probe | 5.7 | 5.2 | −10.5% |
    | insertion | 43.6 | 62.6 | −10.4% |
    | bytes | 137.6 | 134.0 | −0.9% |
    | spectral | 3.3 | 4.9 | −17.5% |

    Overflow checking ([274](274-operators-as-functions.md).5.2) landed after 245, while the kernel set did not
    compile, so its cost on these loops was never measured: each `+ - *` is a branch to a trap, an exit like a
    bounds check, which stops `sum` and `count` vectorizing in every build (16 ms then, 56 and 116 with no polls
    now). Nearly every kernel now keeps such an exit, so the gap reaches beyond the three bounds-check loops,
    and `matmul`'s is gone. In `sum` the poll build's chunk loop loads the array's count once; its cost is the
    chunk counter, a compare and moves per element that strip mining's counter adds beside the loop's own index.
  - **After [122](122-numeric-semantics.md).1** (overflow checks in debug builds only), release, median of 7:

    | kernel | now | no loop polls |
    |---|---|---|
    | sieve | 74.2 ms | −11.9% |
    | matmul | 40.6 | +7.5% |
    | sum | 15.7 | +0.8% |
    | count | 15.7 | +0.1% |
    | probe | 6.0 | −6.0% |
    | insertion | 54.0 | −20.2% |
    | bytes | 140.8 | −0.5% |
    | spectral | 3.1 | +24.9% |

    The counted loops are back at the no-poll speed, and `matmul` and `spectral` run faster with polls than
    without. The gap left is the loops that keep a bounds check: `insertion`, `sieve`, `probe`.
  - **117.2.1 Writes in a loop skip the copy-on-write test.** **Done.** Each array write tested the buffer's
    copy-on-write bits and branched to a copy, a call that can stop, so no loop that wrote an array was strip-mined
    (`insertion` and `sieve` had none), and each write loaded and tested the header. SSAIR's `ArrayUniqueness`
    (after move inference) takes a loop that writes a local array and shares it with nothing: the array is a
    header's parameter and the buffers flowing from it, every use of them in the loop is a write, a count, an
    element read or an edge, a write runs on every iteration (dominates every back edge), and the header has one
    outside predecessor. It makes the buffer unique before the loop and turns the writes into `__arraySetUnique`,
    which the egress emits with no test (`c-types.md` §3.3). Outermost loop first, so a qualifying loop covers the
    loops inside it. A debug build keeps the test on those writes and traps on a marked buffer (`rtUniqueWriteTrap`),
    so the suite's debug runs check the pass. Swift's optimizer does the same (`COWArrayOpt`). `opt.array_uniqueness`
    turns it off (`no_array_uniqueness`). The cost it accepts: a shared array a loop would write is copied before
    the loop even when the loop runs no iteration (an empty buffer is not).
    - Release, median of 7: `insertion` 54.0 → 45.4 ms, `sieve` 74.2 → 65.2; the no-poll gap `insertion` 14.1%,
      `sieve` 9.8%. `sieve`'s three write loops are strip-mined now.
    - **Found later, fixed:** a loop holding a write loop never qualified. The inner loop's header parameter takes
      the outer value and the inner write's result, which joins the buffers only once that parameter has, so the
      first version, checking each parameter as it went, gave up there. The closure now takes a parameter any of whose
      values is a buffer, and checks every join once it is complete. `insertion`'s sort nest qualifies as a whole:
      45.7 → 34.1 ms (`ArrayUniquenessTests.testOuterLoopCoversItsInnerWriteLoop`).
    - Tests: `ArrayUniquenessTests` (the loop made unique, a count and an element read allowed, a call that does
      not take the array allowed; a copy, a call taking it, a store through an element address, another array at
      the back edge, a conditional write each leave the test); `array-uniqueness` (each holder of a copy keeps its
      values; debug, release, GC stress with the heap verifier).
  - **117.2.2 Count and header loads hoisted.** **Done.** A loop loaded the array's count on every iteration, and
    the header where it tested it: LLVM could not tell an element store from the header and count words. The egress
    now tags each access to a buffer's header words (header, capacity, count) and each element store and element
    load with type-based alias metadata, two types that never alias (`LLVMGen.tagArrayHeader`, `tagArrayElement`;
    `c-types.md` §3.1): elements start after the header, and every index is checked against the count. Whatever
    is not tagged (the copy-on-write bits' atomics, `memcpy`, the barrier calls) may still alias anything. So a
    count load leaves a loop that writes elements, and a loop bounded by its array's count (`while i < a.count {
    a[i] = … }`) proves each index in range: its bounds check goes, and LLVM vectorizes it where it can.
    - Release, median of 7: `sieve` 65.2 → 57.7 ms (no-poll gap 9.3%); the rest unchanged. `probe` stores nothing
      in its loop, so the metadata gives it nothing (117.2.4); `insertion`'s gap is its uncounted inner loop's chunking (117.2.3).
    - Suite: `array-write-loop` (built optimized, a loop reading and writing an array bounded by its count
      references no bounds trap), `array-write-loop-control` (with `array_uniqueness: false`, the copy-on-write
      call keeps the count load in the loop and the check stays).
  - **117.2.3 Strip-mined loops whose trip count is unknown.** **Done.** Measured with two unsound variants of the
    strip miner (`insertion` 34.1 ms, no-poll gap 22.5%): with no poll and no chunk counter in an uncounted innermost
    loop, `insertion` takes 28.4 ms and `probe` 5.5 (from 5.8); dropping the polls of the loops that are not innermost
    as well changes nothing more. So the cost was the uncounted inner loop's chunk machinery: the counter (an add, a
    compare and a branch on every iteration, beside the loop's own test), and the poll and setup at each entry; a
    nest's outer polls cost nothing measurable. `insertion`'s shifting loop (`while h >= start && a[h] > v { …; h = h
    - 1 }`) is uncounted because `h - 1` wraps in release ([122](122-numeric-semantics.md).1), so LLVM cannot rule out
    `h` wrapping past the bound and computes no trip count; `probe`'s exit depends on data.
    - **Built** (`LoopPolls.cpp`, `IVExit`, `chunkBound`): when an uncounted loop's latch compares a variable stepping
      by one with a bound the loop does not change (signed or unsigned, `<`, `<=`, `>`, `>=`), each chunk narrows the
      bound to the variable's value 999 steps on (the smaller going up, the larger going down), so the latch keeps
      one test and the loop no counter; the chunk's end tests the loop's own bound to go on or leave. Near the type's
      end, where the narrowed bound would wrap, chunks run one iteration each. A chunk the loop ends in skips its
      poll: the chunk before it polled, and an enclosing loop keeps its own, since a poll that does not run on every
      iteration of that loop never stands in for its poll (`dropDominatedHeaderPolls`).
    - Release: `insertion` 36 → 29.9 ms (no-poll gap 25% → 11%, the same day's control 35.6–36.2); a 300-million-step
      down loop with a bound the compiler cannot see 122 → 98 ms (no polls 90). The time to stop the world beside
      fibers spinning in such a loop (`stop_latency` mode 0, its loop changed to one, built optimized) stayed as with
      the counted loop: p50 7–17 µs, p99 17–32, max ≤ 79 at 2, 4 and 8 carriers.
    - Suite: `strip-mine-bounds` (down and up, strict and not, signed and unsigned, many chunks, another exit, the
      ends of the type; the optimized build's results the debug build's, which does not strip-mine).
  - **117.2.5 Uncounted loops the variable bound does not reach.** **Done** as far as strip mining goes; the rest
    belongs to range facts ([148](148-ssair-optimizer-tier.md).4).
    - **Built:** an uncounted loop's chunk counter counts down to zero, so its latch tests the counter against zero
      (an add and a `cbnz` on ARM64 in place of an add, a compare and a branch). No change measured: the processor
      runs the counter beside the loop's work.
    - **Tried and set aside:** the poll between chunks only, so a loop that ends in its first chunk never polls: no
      gain on `probe` or `insertion` (`insertion` a little slower). And the chunk bound on a header that tests the
      variable while the latch tests data (LLVM rotates `while h >= lo { if a[h] == want { … }; h = h - 1 }` so): a
      header test sees the next value before the iteration runs, so with a `<=` or `>=` test against the type's end
      (`h >= Int.min`) the variable wraps past the bound without failing any one comparison, and a chunk cannot be
      bounded without a counter; such loops keep the counter.
    - **What is left:** with neither the counter nor the poll costing anything measurable, a short uncounted loop
      entered often (`probe` 6%, `insertion` about 12%) pays for the chunk structure itself, the outer loop and the
      chunk's end: 117.2.3's measurement with no strip mining at all is the bound. Closing it means not strip mining,
      or polling, a loop whose trip count is provably small, which needs the range facts of
      [148](148-ssair-optimizer-tier.md).4 (`insertion`'s shifting loop runs at most 63 times; `probe`'s at most the
      table's size). The kernels' numbers move 1–2 ms from one day to the next (`insertion` 29.9 and 31.3 ms for the
      same compiler), so a smaller effect needs runs of the two builds interleaved.
  - **117.2.6 A loop reading a string's bytes is strip-mined.** **Done** (from [182](182-cross-module-inlining.md).4).
    With `String.count` and `byte(at:)` inlined, the `bytes` kernel's loop was call-free on its hot path, yet kept its
    poll every pass (72 ms against 65 with no polls): during optimization the byte's address is the marker
    `nomu.raw.interior(base, offset)` (made the empty inline asm `asm "", "=r,0"` by `nomu-track-frame-addresses`
    afterwards), which `blocksStripMining` (`LoopPolls.cpp`) counted as a call the loop cannot keep. The frame-address
    markers are identities, as `StackChecks.cpp` already treats them, so strip mining now admits them: a stop at the
    chunk's poll records the tracked value as at any other.
    - Release, `tools/loopbench.py --iters 15`: `bytes` 72 → 65.0 ms, the no-poll build's 65.0.
    - Suite: `string-bytes-moving` and `-release` (one carrier sums fresh heap strings' bytes in a strip-mined loop
      while another's allocation moves them; 4 carriers, one-block nursery, six runs in the full tier).
    - Left: the loop reloads the string's home word, volatile, every pass ([178](178-runtime-gc-performance.md).2).
- **117.3 Re-measure once 117.1 lands.** **Done.** The kernel set's loops that a range or an array states are
  `for … in` (`benchmarks/loop_kernels`); a stride (the sieve's multiples, `insertion`'s runs), a loop ending on data
  (`find`, `insertion`'s shift) stay `while`. Same checksum in every build. Release, one carrier, the two sources
  built by one compiler and run interleaved, median of 15 (ms):

  | kernel | `while` | `for` | `for`, no polls |
  |---|---|---|---|
  | sieve | 54.1 | 62.6 | 49.6 |
  | matmul | 37.2 | 57.9 | 37.2 |
  | sum | 14.7 | 103.1 | 101.6 |
  | count | 14.6 | 103.4 | 101.5 |
  | probe | 5.5 | 7.6 | 7.5 |
  | insertion | 28.9 | 31.7 | 28.2 |
  | bytes | 62.0 | 48.1 | 45.0 |
  | spectral | 3.0 | 3.2 | 3.6 |

  The loops do not reach the no-poll speed; the gaps are 117.4's. `bytes` gains because its range evaluates
  `s.count` once, where the `while` reloads the string every pass. 117.1.5's "an array loop matches the `while`" was
  measured with a body that does not vectorize (`t = t &* 31 &+ x`), which hid both gaps.
- **117.4 `for … in` loops reach their `while`'s speed.** **Done.** A micro-test, the sum of a 1,000,000-element array
  200 times: `while` 14 ms; `for i in 0..<a.count` 102 ms, 14 with no polls; `for x in a` 101 ms, 101 with no polls.
  - **117.4.1 Strip mining a range loop.** The loop is strip-mined, but the iterator's exit test ends up as a
    conditional step (`current + (current < count)`) and the loop leaves on the chunk counter alone, so LLVM cannot
    show the index below the array's count: the bounds check stays and the loop does not vectorize. Without polls
    (no strip mining) LLVM makes it the `while`'s loop. `LoopPolls`' counted path meets the `for` loop's shape (its
    exit test in the header, ahead of the body) where the `while`'s differs; find which step makes the conditional
    step.
    - **Found in 285.1:** the conditional step comes from `RangeIterator.next`'s `Option<Int>` meeting at a join, as in
      117.4.2. With 285 done the micro-test's range loop takes 15 ms, its `while`'s (285.5).
    - **Re-measured after 285 and 117.4.4:** `matmul`, `sum` and `count` at their `while`'s speed, `sieve` 59.2 ms
      against 54.5, 49.4 without polls. The conditional step stays in a range loop whose body has control flow of
      its own: LLVM folds `next()`'s two returns into one block, `current + (current < end)`, and simplifies it on
      the back edge only when the back edge leaves the block the test is in. 117.4.3's fix removes it.
    - **Done** (by 117.4.3): `sieve` 54.3, its `while`'s 54.3.
  - **117.4.2 An array loop's `Option`.** Fixed by [285](285-scalar-aggregates.md). The inlined `ArrayIterator.next`
    returns its `Option<Int>` through a join: LLVM sees a phi of the enum's aggregate with a constant `none` coming
    in, which it does not thread, so the loop never takes the counted form the vectorizer needs. Polls or not.
    - **Decided: the egress hands LLVM struct and enum values as scalars** (285), so LLVM threads the tag itself; the
      same aggregate phis appear wherever a struct or enum value meets at a join. Set aside: threading known
      constructors in SSAIR, which fixes this one pattern (kept in [148](148-ssair-optimizer-tier.md) to evaluate).
    - After 285 (285.5): `sum` 111 → 82 ms, `count` 111 → 75, `for x in a` 110 → 82; the rest is 117.4.4.
  - **117.4.3 `probe`.** 38% slower as a range loop, polls or not; its body calls `find`.
    - **Found:** the conditional step of 117.4.1, in the outer loop: `find`'s loop, inlined, keeps the back edge
      away from the test. Its counter is `k + (k < keys)`, a dependency through a compare where the `while` has
      `k + 1`. Polls do not matter (7.6 ms without, 7.8 with, the `while` 5.9). Range facts cannot reach it: it is
      the iterator's state merged at the join, with no load to state a fact on.
    - **Decided: known-constructor threading in SSAIR**, moved here from [148](148-ssair-optimizer-tier.md). The
      `.some` return goes straight to the body and `.none` to the exit, so the state is never merged, for every
      iterator and every body. Weighed: lowering a range loop to a counted `while` in the frontend (as an array
      loop has its own lowering; Kotlin lowers an integer range so), which covers ranges only; an LLVM pass turning
      `x + zext(c)` on an edge taken only when `c` holds into `x + 1`, which depends on LLVM's canonical form.
    - **Done.** `ConstructorThreading` (`src/midend/ssairpasses`), right after inlining, behind
      `opt.constructor_threading` (`no_constructor_threading`). A join holding only the `enumTag` its `switch`
      reads, entered along an edge that passes a `makeEnum`, sends that edge to the case the value has. Rules: the
      join is no loop header, a case threaded to has the join as its only predecessor, the join's parameters are
      read only where such a case dominates (each takes those it reads as parameters of its own), and the
      function's loop headers are the same after, or the function is left as it was. Then a case's enum parameter
      that every edge passes a `makeEnum` of that case to, read only by `extractPayload`, becomes the fields read,
      and the `makeEnum`s left unused go: a value built and matched at once is never built (148's
      escape-analysis use). `loopHeaders` moved from the egress into `ssair`, so the pass and the egress's polls
      read one definition.
    - Unit tests `ConstructorThreadingTests`: a join threaded and its payload forwarded, a join kept for an edge of
      unknown case, a loop-header join and a join read past its cases left alone. Full suite 4,560 cases green;
      unit tests green but `//src/planner:planner_tests`.
    - The kernels as `for` and as `while`, one compiler, 15 interleaved runs, the same checksum (ms):

      | kernel | `while` | `for` | `for`, no polls |
      |---|---|---|---|
      | sieve | 54.3 | 54.3 | 49.1 |
      | matmul | 39.6 | 39.6 | 37.6 |
      | sum | 14.8 | 14.8 | 14.7 |
      | count | 14.8 | 14.7 | 14.6 |
      | probe | 5.8 | 6.2 | 5.9 |
      | insertion | 29.5 | 30.5 | 26.0 |
      | bytes | 64.9 | 48.8 | 47.8 |
      | spectral | 3.0 | 3.0 | 3.7 |

      `probe`'s two builds are the same machine instructions, the counter's `add` scheduled earlier and the
      function placed at another alignment. `insertion`'s `for i in 0..<a.count` reads the count once where the
      `while` reads it every pass, and LLVM shapes the two loops differently. Against 285 (snapshot `after-285.4`),
      `benchmarks/loop_kernels` itself: `probe` 8.1 → 6.3, `sieve` 63.3 → 57.9 (the same source under another
      package name runs 4 ms faster in both builds, from where its code lands); `matmul` 39.0 → 39.7, its inner loop
      one instruction shorter, the `while`'s time; the other kernels and programs within 1.3%.
  - **117.4.4 The barrier on an inlined receiver's slot.** Found in 285.1. Once `ArrayIterator.next` is inlined, its
    store to `self.index` keeps a `writeBarrier` whose object is the iterator's `stackAlloc` slot. The egress lowers
    it as a plain store, but `recordedSlots` counts the barrier as an escaping use, so the slot is recorded, its
    address rides each poll's `deopt` bundle, and LLVM keeps the iterator in memory and reloads the array's count
    every iteration. With 285's prototype, `sum` takes 83 ms and `count` 76; with the barrier dropped too, 16 each,
    the `while`'s. A prototype dropped every barrier whose object is a `stackAlloc` in `BarrierElision` (I7 already
    accepts an unbarriered store into a slot); the other fix is for `recordedSlots` to read a barrier as a
    non-escaping use.
    - **Decided: `BarrierElision` drops a barrier whose object is an address into the frame.** A frame slot's
      content is read as roots at every collection, so its barrier has nothing to remember; `StackPromotion`
      already drops the barriers on the slots it makes, and Go's compiler skips the barrier on a store to a stack
      address after inlining. The SSAIR then holds a plain store, for every later pass. Set aside: `recordedSlots`
      reading a barrier as a non-escaping use, which fixes slot recording alone and leaves the barrier for every
      other consumer.
    - **The frame addresses** (`frameAddresses`, `ShapedLiveness.swift`): `stackAlloc` slots, `fieldAddr` and
      `elementAddr` chains into one, and block parameters that every incoming edge passes one of these, as the
      largest set closed under those rules (a loop passing a slot around keeps it). A receiver that is a field of a
      local struct (`w.it.next()`) has an address into the slot as its owner, which a rule on `stackAlloc` alone
      misses: 83 ms against 15. A mutating method's own `self` stays out; inlined, its owner is the caller's.
      The verifier's I7 accepts an unbarriered store through exactly these, so the pass and the check agree.
    - **Done.** Unit tests `BarrierElisionTests.testDropsBarrierIntoFrameSlot` and
      `testDropsBarrierIntoAddressIntoFrame` (a nested receiver, a slot around a loop, a join with an address into
      a heap object, which keeps its barrier). Suite case `value-refs/receivers`
      (`tests/fixtures/value_ref_matrix/receivers`), across every pipeline and collector leg: a mutating method
      storing young objects into receivers in a local, a field of a local, slots chosen at a join, and fields of a
      mature heap object. With every barrier dropped, I7 rejects the build after `barrier-elision`; with I7
      silenced too, its `stress-mixed` and `stress-promote-all` legs fail. Full suite 4,560 cases green; unit tests
      green but `//src/planner:planner_tests`.
    - Against 285 (snapshot `after-285.4`), release, one carrier, medians of 11 interleaved runs, every output the
      same: the micro-test's `for x in a` 81 → 15 ms, its `while`'s; `sum` 81.8 → 15.7, `count` 74.4 →
      15.6; loops over an array of a struct (285.3's `Array<Flagged>`, an enum field, two `Int`s) 72 → 34, with an
      `if x.flag` 80 → 45; a receiver inside a local struct 83 → 15; the other kernels and the `frames_*`,
      `binary_tree`, `micro_dispatch`, `mem_routines` and `alloc_live` benchmarks within 1.4%.
  - **Order:** 285, 117.4.4, 117.4.1's re-measure, 117.4.3, the kernels against the table above: all done.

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
  array's value at the loop's start: the iterator holds the array's buffer for the loop, and a body that mutates the
  same array copies it once, at its first mutation (as in Swift); after the loop the array is unshared (117.1.6). A mutation is a write to the buffer (`c-types.md` §3): a
  store to an element, a change to part of a value element, or a change of the count; a write through a class
  element changes the object, and copies nothing. A channel loop receives until the channel is closed and drained.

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
