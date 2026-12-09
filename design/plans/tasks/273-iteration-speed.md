# Iteration speed: suite and benchmark runs

**Avenue:** Infra · **Type/Lifecycle:** `tooling · test · perf · done` · **Size:** M · **Status:** done (273.1–273.5) · **Source:** [262](262-collector-gaps.md).5.3.5

## Why

A collector change takes a long time to check. The full suite with `--repeat 3` and the stress settings
(`gc_parallel_min=0`, `gc_verify=1`) is slow, and benchmark comparisons run a fixed 9–21 interleaved rounds of
programs that take up to 2.5 s each (binary-trees depth 21), plus recording runs for pauses.

## To explore

- **273.1** Measure first: time a full suite run and a fast tier, and list the slowest cases (likely
  `gc-wide-shaped`, which takes 34 s of its 60 under the stress settings, the verified runs, and the repeated
  cases).
  **Done.** One host (16 cores, the pool at 14), after a runtime change, so every fixture recompiles:

  | run | wall | compile (summed) | run (summed) |
  |---|---|---|---|
  | fast tier | 66 s | 439 s | 125 s |
  | full tier | 231 s | 1249 s | 1294 s |
  | full tier `--repeat 3`, the compiler unchanged | 503 s | 480 s | 1259 s × 3 |
  | stress (fast tier, `gc_parallel_min=0`, `gc_verify=1`) | 94 s | 63 s | 252 s |

  - The full tier is throughput-bound: 2540 s of work over 14 lanes is 182 s, against 231 s of wall. Its
    slowest case is 19 s, so no single case sets the time.
  - Three groups are 81% of its work: `stack-move-checks` (1200 runs: 391 s compiling, 612 s running),
    `shape` (1900 runs: 312 s, 251 s), `stack-move` (1200 runs: 391 s, 101 s). `enum-layouts` is next (91 s,
    209 s). The flat `gc` cases are 67 s.
  - A `stack-move-checks` run takes 1.4 s against near zero without the setting, two thirds of it system time
    (a stack moved at every function-entry check): 1200 of them are half the tier's running.
  - Compiles with the compiler unchanged still cost 480 s summed (1432 builds, about a third of a second each:
    cache lookups and links).
  - `--repeat 3` runs every case three times: 2.2× the full tier's wall.
  - The stress run's time is a handful of verified cases: `gc-wide-shaped` 34 s, `gc-dense-fields` 27 s,
    `gc-anybox` 13 s.
  - A collector change in 262 cost about 10 minutes of suite (the full tier three times, then the stress run)
    plus benchmark comparisons of 5–21 interleaved rounds of up to 2.5 s programs per variant.
- **273.2** A collector tier: tag the cases that exercise the collector (the gc-, gen-, aging and actor
  fixtures) and run that tier while iterating; the full tier and the stress settings before a change lands.
  **Done.**
  - `--select collector --tier full`: named selections in `suite.yaml` (`selections`), each taking the flat
    cases of some areas (`cases/<area>.yaml`) and the group runs matching a `where`. `collector` is
    `cases/gc.yaml` and every group's runs on the debug pipeline, whose `gc` axis carries every collector leg:
    853 cases in 61 s, against 503 s for the full tier with `--repeat 3`. Two string cases of 19 s set its
    time. Running the collector cases under `gc_parallel_min=0` and `gc_verify=1` takes 120 s (the string
    cases 43 s each), so the stress run stays a before-landing check.
  - `stack-move-checks` keeps two collector legs, `default` and `stress-minor` (a group's `only`): moving at
    every check tests how frames survive a move, which the pipeline decides, and `stack-move` runs every
    collector leg. 1200 runs → 240 (14 s), about a fifth of the full tier's work.
- **273.3** Adaptive benchmark rounds: stop once the variants' spreads separate or clearly overlap (at least 3
  rounds), screen on binary-trees depth 19 and confirm on depth 21; keep the wall/CPU, footprint, pooled-pause
  and survival-by-age scripts in `tools/` (they lived in session scratchpads and were lost).
- **273.4** Variants by runtime setting in one binary where the change is a policy knob, rather than a snapshot
  and a rebuild per variant.
- **273.5** Measure over a spread of heap settings, not one: binary-trees depth 21's promotion moves 3× with a
  1–3% change of `NOMU_GC_PERCENT` ([262](262-collector-gaps.md).5.3.6), so a single setting can show a policy
  effect that is only where minors fall.

273.3–273.5 **Done**: `tools/gcbench.py` (`tools/README.md`).
- `ab`: interleaved rounds, the order rotated each round, stopping from `--min` rounds (3) once every variant has
  separated from the first (no round of one as fast as the slowest of the other) or ties with it (medians
  within 1% or half the first's interquartile range, two rounds later), at most `--max` (15). Binary-trees
  depth 19, three variants: done in 5 rounds, ages 0 separated at +18%, a build that returns no memory tied.
- Variants are `name=binary[,ENV=VALUE…]`: a policy knob is two variants of one binary (273.4).
- `--percents 96,100,104` runs each variant at each percent in every round and compares the sums (273.5); the
  best at each percent is printed beside them. `sweep` does the same with recording runs.
- `pauses` pools reports: minor percentiles, majors, the longest minors with their counters, and survival by
  age from the majors' counters.
