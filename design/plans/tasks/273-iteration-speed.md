# Iteration speed: suite and benchmark runs

**Avenue:** Infra · **Type/Lifecycle:** `tooling · test · perf · not started` · **Size:** M · **Status:** not
started, after 262 · **Source:** [262](262-collector-gaps.md).5.3.5

## Why

A collector change takes a long time to check. The full suite with `--repeat 3` and the stress settings
(`gc_parallel_min=0`, `gc_verify=1`) is slow, and benchmark comparisons run a fixed 9–21 interleaved rounds of
programs that take up to 2.5 s each (binary-trees depth 21), plus recording runs for pauses.

## To explore

- **273.1** Measure first: time a full suite run and a fast tier, and list the slowest cases (likely
  `gc-wide-shaped`, which takes 34 s of its 60 under the stress settings, the verified runs, and the repeated
  cases).
- **273.2** A collector tier: tag the cases that exercise the collector (the gc-, gen-, aging and actor
  fixtures) and run that tier while iterating; the full tier and the stress settings before a change lands.
- **273.3** Adaptive benchmark rounds: stop once the variants' spreads separate or clearly overlap (at least 3
  rounds), screen on binary-trees depth 19 and confirm on depth 21; keep the wall/CPU, footprint, pooled-pause
  and survival-by-age scripts in `tools/` (they lived in session scratchpads and were lost).
- **273.4** Variants by runtime setting in one binary where the change is a policy knob, rather than a snapshot
  and a rebuild per variant.
