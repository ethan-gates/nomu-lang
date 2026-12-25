# Channel programs under stack moves and collection stress: hangs, wrong results, crashes

**Avenue:** Risk · **Type/Lifecycle:** `bug · llvm passes · gc` · **Size:** M · **Status:** done ·
**Source:** found in [287](287-egress-value-explosion.md).2 and 287.3, whose debug code made it show in debug builds.

## What

Two fixtures that wait on channels sometimes hung, printed a wrong result, or crashed, on 4 carriers with stack
moves and collection stress together (`gc_stress_bytes` 65536, `stack_move` 1):

- `tests/fixtures/select_stress` (suite case `select-stress-stack-move`), which waits in `select`;
- `tests/fixtures/task_library` (suite case `task-library-stack-move`), whose fibers wait in `Task.join` and
  `Channel.receive`.

The crashes were a segfault at a small address (`0x10`, `0x20`, `0x50`) on a carrier or the collector's coordinator
thread, and an abort; `task_library`'s came after its `late` line, where four fibers join a `Task<Msg>` while
another allocates.

## Cause

A fiber's body takes its environment (the managed object holding its captures) as a raw pointer, the C entry's
argument, and its first instruction makes it managed (an `asm` and an `inttoptr`), ahead of the stack check. The
pass that places the entry check (`src/llvmpasses/StackChecks.cpp`, `placement`) puts it before the function's
first call. It counted that `asm` as a call, so the place it chose was above the check, and its test of the
instructions a moved check passes (`passable`) looked only forward from the check. The check moved above the
conversion.

The stop at that check (a stop-the-world raised as the fiber started, or a preemption) then held the environment
as a raw word in a register, which no stack map records, and `rtSchedFiberMain` had already cleared the fiber
record's root for it (`fib+32`). A collection there freed the environment or reused its memory, and the fiber read
its captures from it. In `task_library` that gave a `Task` buffer address of `0x40` (an array buffer's capacity, in
the reused memory), a `join` that never ends (a "channel" reading as closed and empty), and a wrong `Msg`. The heap
verifier saw the same at the next collection: a channel buffer reachable at its old address, with its forwarding
bit set.

The check moves only when the instructions after it in the entry block are all passable: a body that begins with
a loop (here `Task.join`'s), and no stores to slots. Release builds remove those stores, and 287's debug code no
longer emits them, which is why release builds failed from before 285 on and debug builds only from 287.2 on.
Stack moves widen the window: a resume takes the scheduler lock to move the stack before the fiber runs, and a
stop-the-world raised meanwhile lands on the fiber's first check.

## Fix

`passable(CI, At)` checks the instructions the check passes in either direction: moving later, those from the
check to `At`; moving earlier (`At` dominates the check), those from `At` to the check. An `asm` is not passable,
so the check stays below the conversion, and the environment crosses the stop as a managed pointer the statepoint
records: the slow path spills it to a stack-map slot.

Found on the way, in 287.3: `payloadScalars` gave nothing for a zero-sized payload field (an `Option<Void>`'s, a
`Task<Void>`'s result). Its LLVM storage is a placeholder byte, which lies in no word of the payload, and the
function returned without a value or an error, so `select_stress` failed to compile in release ("unmapped SSA
value"). A zero-sized field now reads as zero and makes no leaves when its enum is built, and the function's other
silent failures report errors. An empty field beside other fields is a separate gap, from before 287:
[289](289-zero-sized-fields.md).

## Evidence

Before the fix. `select_stress`: runs of the fixture's binary, half on 1 carrier and half on 4, 6 s each
(`timeout` counts a hang):

| compiler | build | failures |
|---|---|---|
| before 285 (snapshot `before-285`) | debug | 0 of 120 |
| before 285 | release | 3 of 120 |
| after 285.4 (snapshot `after-285.4`) | debug | 0 of 80 |
| after 285.4 | release | 2 of 80 |
| after 287.2 | debug | 13 of 80 |
| after 287.2 | release | 1 of 80 |

`task_library`: runs of the fixture's binary on 4 carriers, 20 s each:

| compiler | build | failures |
|---|---|---|
| after 285.4 | debug | 0 of 600 |
| after 285.4 | release | 6 of 40 (3 hangs, 3 wrong) |
| after 287.3 | debug | 6 of 20 (5 hangs, 1 crash) |
| after 287.3 | release | 7 of 40 (4 hangs, 3 wrong) |

Under the suite with 287.3's compiler, `task-library-stack-move --repeat 40` passed 31 of 40, and 40 of 40 with the
compiler from after 285.4.

In every failing `task_library` binary the joiner's entry runs the check before the conversion (`mov x9, x0` after
`b.lo`); in after-285.4's debug build, which never failed, the conversion comes first. After-285.4's release build
of `select_stress` does the same in two of its six fiber entries. In the fixed builds of both fixtures, debug and
release, every fiber entry converts first.

After the fix, runs of the fixtures' binaries with stack moves and collection stress, 8 s each, on 4 carriers unless
noted: `task_library` 0 of 120 in release (30 of them with the heap verifier on) and 0 of 90 in debug;
`select_stress` 0 of 110 in release (30 with the verifier, 30 on 1 carrier) and 0 of 90 in debug.

## Work

- **288.1** Find the cause. Done (above).
- **288.2** The fix, in `placement`'s test of what a moved check passes. Done.
- **288.3** Regression cases. Done:
  - `fiber-entry-stop` and `fiber-entry-stop-release` (`tests/fixtures/fiber_entry_stop`): fibers that join a task
    first, started while others allocate. The after-285.4 compiler's release build fails it 20 of 20 runs (14
    crashes, 6 hangs); the fixed builds pass every run.
  - `select-stress-stack-move-release` and `task-library-stack-move-release`, so the two fixtures run in release
    too (the suite's cases otherwise build debug only, which is how the `Option<Void>` failure went unseen).
  - `enum-layouts/empty_fields` (`tests/fixtures/enum_layout_matrix/empty_fields`): an `Option<Empty>` and a case
    whose only field is empty, across every pipeline. Without the zero-size read it fails to compile in debug and
    release.
- **Acceptance:** the cases pass `--repeat 100` on every build configuration. Met: `task-library-stack-move`,
  `select-stress-stack-move` and `fiber-entry-stop`, each in debug and release, 100 of 100; the full suite passes all
  4,614.
