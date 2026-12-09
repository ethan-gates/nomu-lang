# tools/

Integration drivers live in the declarative suite (`tests/suite/`), run by the `compiler-test`
harness (see `tests/README.md`). What remains here runs across the whole example corpus or measures
performance, which the per-case suite does not express.

## Run the suite

```
bazel build -c opt //src/nomu-cli:nomu //src/compiler-test:compiler-test
bazel-bin/src/compiler-test/compiler-test tests/suite
```

## Scripts

- `escape-diff.sh` — builds and runs every example module with escape analysis on and off
  (`-c no_escape`) and asserts identical output and exit status, on one carrier.
- `gc-baseline.py` — times the benchmark workloads on 1 and 4 carriers, under the `genimmix` and `immix` plans (best
  of N runs), and records each run's GC report metrics (cycles, pauses, time to safepoint, peak heap).
- `gcbench.py` — compares collector variants (task 273). A variant is `name=binary[,ENV=VALUE…]`, so one
  binary under two runtime settings is two variants. `ab` runs interleaved rounds and stops once each variant
  has separated from the first or ties with it (at least `--min` rounds, at most `--max`), optionally summing
  each round over a spread of `--percents` (`NOMU_GC_PERCENT`); it prints best and median wall, median CPU and,
  on darwin, mean and peak footprint. `sweep` makes one recording run per variant per percent (a `gc_record`
  build) and prints promotion, majors, collector time and the longest pause. `pauses` pools the reports in
  some directories: minor percentiles, majors, the longest minors, and promoted bytes still live at the next
  major by the minors since promotion. Screen on binary-trees depth 19, confirm on depth 21.
- `memcap.py` — runs a command under a memory cap and a time limit (default 2 GB, 60 s), killing it past
  either (`--stop` freezes it for a debugger instead); macOS does not enforce `ulimit -v`. For iterating
  on new tests and compiler features; the suite's steady-state cases run without it.
- `perf-tier.py` — times benchmark workloads under each optimizer-pass configuration (best of N runs)
  and flags any configuration whose output differs from the all-passes-off baseline.
- `frames-ir-cases/` — hand-written IR cases for task 243's claim 1 (stack addresses as tracked values
  through the statepoint rewrite and the arm64 backend); `run.sh` prints each case's code and records.
- `frames-ceiling.py` — builds the `frames_*` workloads (and a few others) under the `measure_*` configs,
  which remove a cost of finding roots unsoundly, and reports each one's change in time against the sound
  build (task 243.1), without the stack check (`--configs no-stack-checks`, task 104.2.5), or with libc
  called directly on fiber stacks (`--configs libc-direct`, task 104.3.3). Runs with a
  nursery large enough that nothing collects.
- `frame-depth.py` — reads a build's frame tables (the `<stem>.frames` beside each object: every function's
  frame size, direct calls, indirect callers and address-taken functions) and reports what the link's check
  measures (task 104): the deepest chains of unchecked frames below checked functions, the slow path's
  depth and the largest checked frame. `python3 tools/frame-depth.py build/<pkg>/<pkg>.frames
  build/_external/nomu.nomu/runtime/runtime.frames …`. `NOMU_FRAME_SIZES=1` also prints each table at build.
- `frame-stackaddr-asm.py` — scans linked arm64 binaries for stack addresses (computed from `sp`/`x29`) held
  in callee-saved registers across statepoint calls, and stores of stack addresses; a heuristic linear scan
  (task 241). `python3 tools/frame-stackaddr-asm.py <binaries…>`.
- `frame-stackaddr-ir.py` — classifies the non-GC pointers live across each statepoint in post-rewrite LLVM
  IR (`NOMU_DUMP_LLVM=1 nomu build --emit-llvm …` writes `<object>.post.ll`) by origin: alloca, parameter,
  load, call (task 241).
- `snapshot.py` — an inventory of toolchains built from this checkout (task 257). `bazel run -c opt //:publish --
  [--label …] [--memo …]` builds the opt `nomu` and keeps it under the host cache's `toolchains/<identity>/` with
  its memo, label and uncommitted patch (`//:install` puts it in `bin/` instead); `list`, `show`, `path`, `edit`,
  `rm` and `clear` manage them. To compare compilers, publish each variant and run them by their snapshot
  paths: read nothing from `bazel-bin` or `bazel-out`, which a rebuild overwrites and which point into the
  shared Bazel cache. Use a snapshot by its path:
  `$(tools/snapshot.py path <label>) build …`. To snapshot an older commit, check it out in this tree and
  publish; a copy of the tree elsewhere has its own Bazel output directory and rebuilds LLVM. It works on the
  checkout it runs in, so a commit older than the script takes a copy of it kept outside the tree.
  The tree's `cfg.yaml` sets `cfg.unknown_settings: ignore`, so a snapshot skips settings added after it was
  built; a snapshot from before that key existed rejects the file.
- `stackmap-count.py` — counts the GC frame table's functions, stops (statepoints) and root locations in a
  binary or object, with its section sizes.
- `workspace_status.sh` — feeds the build's commit stamp (`.bazelrc`).

`install/` is unrelated tooling, left as-is.
