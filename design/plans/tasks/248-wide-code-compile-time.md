# Compile time on wide code: superlinear in fields and expression length

**Avenue:** Infra · **Type/Lifecycle:** `perf · compiler · needs-investigation` · **Size:** M ·
**Status:** found, not started · **Source:** [104](104-fiber-stack-strategy.md).2.4's oversized-frame check
and the deep-expression crash

## The finding

Compile time grows faster than the input on wide code. Debug builds, release compiler, one module:

| input | size | build |
|---|---|---|
| a struct built from an array and summed in 100-term pieces | 1,700 fields | 14 s |
| the same | 4,500 fields | 171 s |
| one expression `a * 0 + a * 1 + …` | 1,700 terms | 1.9 s |
| the same | 20,000 terms | 24 s |

Ordinary programs are unaffected; generated code (wide records, large tables) would hit it.

**`runtime`'s lowering.** SSAIR lowering of the `runtime` package takes 2.2 s, about half its compile and most of
an uncached build's time; [217](217-build-graph-granularity.md).1 recorded 174 ms. Every other module's lowering
takes at most 5 ms. A sample puts nearly all of it in `removeTrivialParams` (`FunctionLowerer.swift`), which
starts its scan again from the first block after each parameter it removes and rewrites the whole function each
time, so a large function's cost grows much faster than its size. What made it grow since 217.1 is not yet known.

## To do

- **248.1** Profile both shapes and find the passes that scale badly (`nomu build`'s timings report per stage).
- **248.2** Fix or bound them; add a timing check over a wide fixture.
- **248.3** `checkExpr`'s frame is about 6.8 KB per level: moving its large cases into separate functions would cut
  the stack each nesting level needs and may speed checking.
- **248.4** `removeTrivialParams` in one pass over the function (a worklist of the parameters a removal can make
  trivial), and find what grew `runtime`'s lowering since 217.1.

## Refs

`tests/fixtures/deep_expression`, `tests/fixtures/wide_signature`; `src/nomu-cli/sources/main.swift`
(`runOnLargeStack`).
