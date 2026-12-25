# Strip mining a counted loop whose trip count takes a division

**Avenue:** Risk (the performance thesis) · **Type/Lifecycle:** `perf · compiler · bug` · **Size:** S ·
**Status:** done · **Source:** [290](290-local-linkage.md).1, where `loop_kernels`' `sieve` slowed 4% once
its size reached its loop as a constant.

## What

`nomu-strip-mine-loops` ([245](245-loop-strip-mining.md), `LoopPolls.cpp`) runs a loop whose exit count SCEV knows
in chunks of `min(remaining, 1000)` iterations, and expands the exit count at the preheader whatever the expansion
costs. For a loop stepping by a value known only at run time, the count is a division: `sieve`'s marking loop,
`while m < n { flags[m] = 0; m = m + p }`, divides `n - m` by `p` each time it starts, about 150,000 times a round
over short runs. Its uncounted form, the latch's test `and`ed with the chunk counter, divides nothing.

`sieve` with its size a constant inside the function, today's compiler, release, median of 9: 57.5 ms against 54.6
for the size as a parameter, where SCEV knows no exit count.

## Work

- **292.1** The rule, built and measured. **Done.**
  - A loop whose latch compares an induction variable stepping by no constant (`countDividesByStep`) is strip-mined
    in the uncounted form, its latch's test `and`ed with the chunk counter. Such a loop's accesses through the
    variable stride by the step, which the vectorizer rarely takes, so the counted form buys it little. A bound that
    divides (`i < n / k`) keeps the counted form: its division is computed before the loop.
  - `sieve`'s marking loop with a constant size is now the same instructions as with a parameter. Release, `sieve`
    with a constant size against a parameter: +4.1% before, +1.2% after (median of 9); +2.5% before, +1.1% after
    (median of 21, on a slower machine state). The 1% left comes from the code around the loop, placed differently.
  - The kernels and the benchmarks (`loop_kernels`, Richards, `binary_tree`, the `frames_*` set, `micro_dispatch`,
    `mem_routines`, `alloc_live`): the code of every binary but `frames_loops` is byte for byte the same;
    `frames_loops`, which has such a loop, is 1.7% faster.
  - Suite cases `strip-mine-steps` and `-release` (`tests/fixtures/strip_mine_steps`): loops stepping by a run-time
    value, up and down, of one, several and past the bound, and a sieve over a constant size; the optimized build's
    results match the debug build's. Under the old rule the fixture's optimized build divides in `sieve` and `main`.
  - Full suite, full tier: all 4,616 pass.
- **Acceptance:** `sieve` with a constant size at the speed of `sieve` with a parameter (its loop the same
  instructions, within 1.1%); no kernel slower. Met.

## Dependencies & relationships

- **Before** [290](290-local-linkage.md), whose constants reach more loops.
- **Touches** `src/llvmpasses/LoopPolls.cpp` (`stripMineLoops`), [245](245-loop-strip-mining.md).
