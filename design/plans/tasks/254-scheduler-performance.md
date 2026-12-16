# Scheduler performance: the gaps left after the run queues

**Avenue:** Risk (the "better than Go" concurrency thesis) · **Type/Lifecycle:** `perf · in progress` ·
**Size:** M · **Status:** in progress — remeasured once [236](236-fiber-preemption.md),
[237](237-handoff-primitives.md), [250](250-fiber-task-surface.md) and [104](104-fiber-stack-strategy.md) were done;
254.1 closed by 237; 254.2 (steal patience), 254.8 (an inlined runtime loop that polled) and 254.9.1 (one
searcher) done; 254.9.2 done by [281](281-mailbox-cache-lines.md); 254.4, 254.6, 254.7 and 254.9.3 open; paused while the language is built out. On resuming, measure first: the wake system calls on the fan-in receiver's path, which bound what 254.6's fiber-aware lock could save, then why senders park more often than Go's (254.9.3); a scheduler change needs high confidence for its maintenance cost ·
**Source:** [235](235-scheduler-run-queues.md)
(235.4.2, 235.7, 235.8)

## What

[235](235-scheduler-run-queues.md) gave each carrier its own run queue, took the idle path, channels and actors
off the scheduler lock, and measured the result against Go (235.6). Three gaps remain, each investigated far
enough to know its cause or to rule out the obvious ones:

- one carrier pays a few ns more per handoff than before 235 (254.1);
- fan-in across carriers moves its senders between carriers on every value (254.2);
- most wakes on several carriers find nothing to do (254.3).

Where these stand against Go, from 235.6 (best of 7, ns; Go with GOMAXPROCS as carriers):

| benchmark | 1 | 2 | 4 | 8 | Go 1 | Go 2 | Go 4 | Go 8 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `pingpong_channel` (`go chan`) | 56.1 | 58.4 | 62.7 | 85.1 | 84.5 | 86.5 | 108.1 | 108.3 |
| `stream_channel` | 21.9 | 23.1 | 25.0 | 35.8 | 21.2 | 27.0 | 29.2 | 27.8 |
| `fanin_channel` | 22.6 | 162.6 | 74.9 | 91.5 | 21.1 | 31.9 | 54.7 | 57.2 |
| `pipeline_actor`, no work | 180.2 | 125.0 | 135.9 | 225.8 | 163.2 | 119.6 | 104.9 | 98.7 |

`pipeline_actor`'s row was measured on runs with no collections; under [230](230-heap-sizing.md)'s heap sizing the same
source collects and ran 312 / 254 / 205 / 264 ([261](261-actor-follow-ups.md).3, .5). With messages in a pool (261.4)
it is 96 / 90–160 / 74 / 260, ahead of Go through 4 carriers and still behind at 8.

## Depends on

Tuning the scheduler before the features that change its hot paths would be measured against a scheduler that
is about to change, so this task comes after them:

- **[236](236-fiber-preemption.md), preemption.** It decides the stop points (loop polls kept and strip-mined,
  function-entry polls, or signals), which 254.3's deferred wake fires at, and adds a check to the poll or the
  entry that every handoff pays. Its monitor and slices also change when a carrier gives up a fiber.
- **[237](237-handoff-primitives.md), handoff primitives (done).** A direct switch from a readier to the fiber it
  readies skips the run queue, the pick and the wake, which is most of what 254.1 measures, and changes which
  carrier a handed-off fiber runs on, which 254.2's steals depend on. 237 also removed the clock read from every
  pick and switch (`runtime.md` §1.1).
- **[250](250-fiber-task-surface.md), the fiber and task surface, through 250.8 (done).** 250.3 replaces the join with
  a `Task` over a one-shot channel (the spawn and join that `forkjoin_fiber` measures); 250.5 adds `select`,
  whose waiters change how a channel operation parks and wakes, and with it [135](135-cancellation-continuations.md)'s
  one-shot continuation, if parking moves onto it; 250.8 shrinks the fiber record each switch touches.
- **[104](104-fiber-stack-strategy.md), fiber stacks, through 104.5 (done).** Shrinking stacks at collections (104.4)
  and stacks pooled per carrier (104.5) change what a spawn costs and what `rtSchedRun` does at a stack move.
  Starting sizes, tuned later in [258](258-runtime-policy-tuning.md), change it again; rerun then.

Rerun 235.6's comparison once all four are in, then take whichever of 254.1 to 254.3 still shows. A gap with Go need
not close here if other planned work is expected to close it; record the expectation instead.

## Remeasured

With all four in (`tools/pingpong.py`, best of 7, ns; Go 1.27 with GOMAXPROCS as carriers):

| benchmark | 1 | 2 | 4 | 8 | Go 1 | Go 2 | Go 4 | Go 8 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `pingpong_channel` (`go chan`) | 45.1 | 54.8 | 54.1 | 54.4 | 81.7 | 94.5 | 110.8 | 111.5 |
| `stream_channel` | 20.7 | 23.0 | 26.1 | 34.7 | 20.4 | 27.6 | 29.3 | 29.3 |
| `fanin_channel` | 20.5 | 169.0 | 79.6 | 102.5 | 20.5 | 34.5 | 56.4 | 58.8 |
| `fanout_actor`, no work | 28.6 | 30.0 | 41.7 | 104.9 | 37.0 | 63.2 | 70.8 | 84.7 |
| `pipeline_actor`, no work | 88.8 | 91.2 | 70.0 | 247.7 | 163.9 | 122.1 | 102.5 | 96.7 |

The one-carrier cost is gone (254.1). Fan-in across carriers is unchanged and the largest gap (254.2). On 8
carriers the stream, the fan-out and the pipeline fall behind Go while 4 carriers lead it: short work spreading
across 8 carriers (254.7, 254.9). `tools/schedbench.py` also runs `mixed_fiber`, which hung on 4 carriers in two
runs of seven (254.8).

## Steps

- **254.1** The one-carrier cost (from 235.7). **Closed by [237](237-handoff-primitives.md):** `pingpong_channel` on
  one carrier takes 45 ns a hop, below the 47 measured before 235; the direct switch skips the pick and the
  switch back, and 237 removed the clock from the pick. What was measured before 237: `pingpong_channel` took
  about 8 ns more a hop on one carrier than before 235. Interleaved A/B, median of 15, ns per hop: the runtime before 235.2 47; after 235.3 55;
  without dyld stubs (hidden visibility) 55; readying under the scheduler lock again 59; the owner's slot
  operations as plain loads and stores 59. So neither the stubs nor the atomics are the cost, and builds that
  only remove work measure 3 to 4 ns slower, a sign of code placement or branch prediction. Other one-carrier
  workloads are even or better (`stream_channel` 19.7 → 19.2, `forkjoin_fiber` 348 → 213). Untried:
  - **The clock on every pick.** `rtSchedFind` reads `Runtime.ticks()` on every pick, a `mach_absolute_time`
    call through the libc stack switch (`nomu_libc_mach_absolute_time`). Called directly on the fiber's stack
    it costs about 4.5 ns and stays monotonic across threads (254.3); it needs `FrameTable.noStack` to admit it.
  - **The loop's shape.** The pick, run and switch-back are separate calls (`rtSchedFind`, `rtSchedRun`,
    `rtSchedSwitchedBack`).

  Hidden visibility was tried and reverted: the link strips local symbols (`-x`), so the runtime's names left
  profiles and crash reports.
- **254.2** Fan-in across carriers (from 235.8). `fanin_channel` on 2 carriers takes about 160 ns a value (22 on
  one, Go 32). Counted: about 500 wakes but 3.9M steals in 4M values, one per value. The receiver readies a
  blocked sender each time it frees a buffer slot; the readied sender goes to the ring, the other carrier steals
  it at once, it sends one value into the full channel and parks again, so the senders move between carriers on
  every value. 235.3's figure for 2 carriers (25 ns, beating Go) rested on a lost wake fixed in 235.4.3: with
  wakes suppressed, the second carrier slept and fan-in ran on one carrier. Tried: making a carrier that finds
  work only elsewhere search (look once a microsecond) instead of stealing at once; no change, since the steals
  come from the pick itself. Untried: a steal policy that leaves a just-readied fiber to its owner (Go's
  `runqsteal` takes `runnext` only after 3 µs, but not the ring), or a cheaper cross-carrier handoff.

  **Built: steal patience.** A steal whose run ends within 1 µs makes the stealer patient: for the next 3 µs (the
  slot's steal age) it leaves other carriers' queues alone, while aged slots and the global queue stay open to it.
  If another carrier's queue still holds work, it waits out the patience searching, so readyings meanwhile skip
  their wakes. A longer run ends patience. The run is timed from the steal to the carrier's next switch back
  (`rtStealMark`, `rtStealSettle`): two clock reads a steal, and none on a switch.
  Settings: `NOMU_STEAL_SHORT_NS` (1000; 0 turns patience off), `NOMU_STEAL_PATIENCE_NS` (3000);
  `tools/schedbench.py --configs no-patience` turns it off.

  Why, from counters on 2 carriers (a temporary build): every one of the 4M values cost a sender park (3.73M), a
  steal of one fiber from the receiver's queue (3.58M) and a kick from its slot into that queue (3.58M), with 1.45M
  contended channel-lock takes; the receiver parked 2,258 times. On one carrier the senders parked once per 65
  values. Go's trace of the same shape on 2 procs: the receiver parks once per 68 values and each sender sends
  about 36 values a run. When Go's receiver frees slots it readies the four parked senders within about 120 ns,
  before the other proc reacts; the sender queue empties, the receiver drains the buffer and parks, and a
  receiver-sender pair passes batches of 64 on one proc while the other proc runs a sender that streams for up to
  12 µs. Here the second carrier searched and stole each kicked sender within nanoseconds; the sender sent one
  value into the full buffer and parked back into the sender queue, so the queue never emptied. Go runs on about
  1.3 cores there (0.26 s user over 0.27 s); this used both carriers in full. Patience holds the stealer back long
  enough for the receiver to empty the sender queue, and the batching follows.

  Tried and dropped: spinning 4096 times on the channel lock before sleeping, in place of 128. On 2 carriers no
  change; on 4 and 8 slower (80.7 → 92.0, 104.0 → 121.0 ns) with more CPU. The lock's sleeps follow from the
  churn (6,302 on 2 carriers, 160,953 on 4, 181,312 on 8); 254.6 holds them.

  Patience on against off in one binary (`NOMU_STEAL_SHORT_NS=0`), on a quiet machine, interleaved rounds (median
  of 7; ns per value, CPU ms), at 1 / 2 / 4 / 8 carriers:

  | `fanin_channel` | off | on |
  |---|---|---|
  | ns per value | 20.8 / 170.0 / 71.2 / 97.4 | 20.7 / 42.0 / 60.3 / 78.7 |
  | CPU ms | 85 / 1,373 / 795 / 1,582 | 85 / 322 / 637 / 1,118 |

  Go: 21.0 / 31.9 / 54.4 / 57.2. Every other workload in `tools/schedbench.py` (`pingpong_fiber`,
  `pingpong_actor`, `fanout_actor`, `forkjoin_fiber`, `pipeline_actor`, `producer_fiber` with its wait
  percentiles, `sleepers_fiber`, `mixed_fiber`, `idle_fiber`, `pingpong_channel`, `stream_channel`, `server_sim`
  with its latencies) is even within noise in time and CPU; the cells that differed at 7 rounds (`fanout_actor`,
  `forkjoin_fiber` and `pipeline_actor` on 8 carriers, `producer_fiber`'s waits on 2) came out even or better at
  15. `mixed_fiber`'s pair on 2 carriers ends at about 4 ms or about 25 ms from run to run, with or without
  patience (60 interleaved runs each: 17 slow with it, 27 without), so its median over a few rounds lands on
  either side. Earlier runs against the compiler before 254, on a machine loaded by another program, agree.
  Thresholds compared there: 3 µs as the short run cost `fanout_actor` on 2 carriers (no work 34 → 56 ns, 100 ns
  jobs 85 → 112) for about the same fan-in; 500 ns matched 1 µs everywhere measured.

  **254.2 done.** Fan-in stays behind Go on 2, 4 and 8 carriers (42 / 60 / 79 against 32 / 54 / 57); the rest
  moves to 254.9.
- **254.3** Wake churn (from 235.4.2, set aside there). **Moved to [237](237-handoff-primitives.md)**, which builds the deferred wake below with a direct switch at park. On several carriers nearly every wake is wasted: the
  readied fiber runs on the readier's carrier moments later, the woken carrier searches its window, finds
  nothing and sleeps, and the next readying wakes another, a system call on the readier's path each time. Go's
  `wakep` does the same, which is why `go chan` sits near 100 ns on 8.

  Policy rule: a choice that departs from Go's must improve CPU use or unpark latency without giving up the
  other. That rules out a searcher that keeps spinning while handoffs continue (CPU for latency; Go caps its
  spinners) and a monitor that wakes for aged slots (latency for CPU).

  Acceptance: equal or better on every scheduler benchmark (`tools/schedbench.py`: `pingpong`, `stream`,
  `fanin`, `forkjoin`, `producer`, `mixed`, `idle`, `sleepers`) on 1, 2, 4 and 8 carriers, in both wall time and
  CPU time, beyond run-to-run noise. Large concurrent programs would be the better test; none exist yet.

  The candidate, the deferred wake: a readying that only fills the carrier's next slot owes a wake instead of
  making it. The readier settles it at its next scheduling point: a park drops it (the readied fiber runs
  here), a safepoint poll or a blocking or foreign call fires it. A readying that leaves more work than the
  carrier takes next wakes at once. Go makes this wake and then mostly wastes it: its stealers already wait 3 µs
  before taking another processor's next slot. Gap: loop-free code reaches no poll, the gap
  [236](236-fiber-preemption.md) closes with polls at function entry. If 236 removes loop polls instead, the
  deferred wake reverts to waking at once.

  Measured with a probe: the time from a readying into an empty slot to the readier's next switch back to its
  carrier. On every handoff workload (`pingpong_fiber`, `pingpong_channel`, `stream_channel`, `forkjoin_fiber`,
  `mixed_fiber`) at 1 to 8 carriers, over 99.9% of readiers switched back within 1 µs; the deferred wake would
  drop those wakes (on 8 carriers 40,102, 29,274, 22,229, 48 and 4,330 system calls). `producer_fiber` is the
  opposite: the readier computes for about 20 µs, so each of its 20,000 wakes is needed.

  Built and measured, then set aside as more work than its place among the performance tasks warranted. What
  was built: an owed wake per carrier, counted in the poll's word (`rtStopWorld`: bit 0 the stop request, the
  rest twice the carriers owing), so the poll stayed one load and a branch; a park dropped it, and the poll's
  slow path made it once 1 µs old; a carrier whose owed wake a poll had to make woke at once afterwards, until a
  readying was followed by a park within the grace. Against waking at once: `pingpong_channel` on 8 carriers
  90 → 55 ns and CPU 707 → 57 ms; `stream_channel` and `fanin_channel` on 8 better; CPU lower nearly everywhere.
  Not universal: `pingpong_fiber` on 2 carriers slower (the readier passes two polls per hop, each a slow-path
  call while its wake is owed). What it needs before it returns:
  - **A cheap clock on a fiber** (shared with 254.1; the choice is [259](259-libc-or-own-per-routine.md) 259.4). Reading `cntvct_el0` inline costs 0.25 ns but is
    unordered: across threads it read up to 125 ticks (5 µs) behind a published value, past the 3 µs steal age,
    and slots were stolen early (`pingpong_channel` on 8 carriers 90 → 250 ns). A direct call of
    `mach_absolute_time` restored the baseline.
  - **A poll that skips the owing readier's own passes**, or fewer of them: in handoff loops the readier passes
    its loop-header poll between readying and parking.
  - **Large concurrent programs** to judge it by.
- **254.4** The context switch (from [250](250-fiber-task-surface.md) 250.8.2, which moved the callee-saved
  registers onto the fiber's stack). Two items, judged on P-core cycles from the hardware counters
  ([265](265-compiler-dev-loop.md)):
  - **The E-core gap.** On E cores the switch costs about 2% more cycles a hop than 250.8.1's record-based one;
    on P cores it costs fewer.
  - **The target's saved SP by value.** `rtSwitch` takes a pointer to the slot and starts with a dependent
    load, which delays resolving the `ret`'s misprediction. A prototype where the caller loads the SP early and
    passes the value made `pingpong_fiber` at 1 carrier 0.9 ns a hop faster than 250.8.1 (250.8.2: 0.4).
    `ctx_swap` and the scheduler test fixtures use the pointer form and need updating.
- **254.5** Fibers left queued on a busy carrier (from [104](104-fiber-stack-strategy.md) 104.5.2). **Done** by
  [235](235-scheduler-run-queues.md).9, which adopted the rule below and measured every scheduler workload with
  it (no time regression; `fanin_channel` on 8 carriers 23% more CPU). A searcher
  that finds work wakes another only when its own local queue or the global queue still holds work
  (`rtSchedLoop`). Work left in another carrier's local queue gets no searcher, and with no preemption it waits
  until that carrier's fiber parks. Four compute-only tasks started together on 4 carriers ran on about 2: 158 ms
  against 300 on one carrier. Go wakes another searcher whenever a searcher finds work and none is left
  searching (`resetspinning`). That rule, tried as an experiment and reverted: the same tasks 84 ms;
  `deep_recursion` at 4 carriers 80 → 44 ms (Go 35). It adds wakes, so it meets 254.3's wake churn; judge it by
  254.3's acceptance (every scheduler benchmark at 1, 2, 4 and 8 carriers, wall and CPU time).
- **254.6** A fiber contending for a runtime lock holds its carrier (from [270](270-c-calls-as-stops.md)). The
  runtime's mutexes and channel locks spin, then sleep the carrier in `__ulock_wait`; a sleeping carrier
  neither acknowledges a stop-the-world nor can be handed off. The wait is short because a lock holder never
  stops while holding a runtime lock. Parking the contending fiber instead (a fiber-aware lock) frees the
  carrier; measure contended channel and select workloads first. `fanin_channel` before 254.2 slept a carrier
  on the channel lock 6,302 / 160,953 / 181,312 times on 2 / 4 / 8 carriers in 4M values; remeasure with
  patience.

  Remeasured after 281 (`fanin_channel`, the counter build, one run each; per 1,000 values at 2 / 4 / 8
  carriers): channel-lock sleeps 19.7 / 36.4 / 39.8, steals 26.7 / 31.3 / 36.2, carrier wakes by futex 1.4 /
  16.2 / 19.3, at 52.8 / 70.4 / 78.2 ns a value. Samples of a 40M-value run (1 s, 1 ms apart), split by the stack
  each sample falls in: the receiver runs about half the wall time (504 samples on 4 carriers, 524 on 8). Of
  the wall time it sleeps on the channel lock about 6% (59, 62) and makes the unlock's wake system call 6–13%
  (58, 126).
  The four senders together run 843 and 784 samples, 15–26% of it asleep on the lock (132, 205). So the lock's
  sleeps and wakes take 12–19% of the wall time on the receiver; the larger share, about half, is the receiver
  not running. Spinning 4096 times before sleeping (254.2) made 4 and 8 carriers slower.
- **254.7** Small jobs spreading from one actor on 8 carriers (from [237](237-handoff-primitives.md) 237.4).
  `fanout_actor`'s 10-work round is 4% slower than before 237 in steady state (a variant repeating it 300 times:
  254 against 244 ns a job), up to 19% on the single round that follows the no-work round, where idle carriers
  ramp up. Since 237 a searcher ages another carrier's slot from a first-seen word its observers stamp
  (`rtSlotSeen`), where the carrier once stamped its own switch-in. Count wakes, searches and slot takes on both
  compilers during the ramp, as 237.4 did for `stream_channel`.

  Remeasured after [281](281-mailbox-cache-lines.md): the regression is gone. The round repeated 300 times runs
  167 ns a job on 8 carriers (median of 7), against 237.4's 244 before 237 and 254 after; the single round in
  `fanout_actor` runs 85. No snapshot from before 237 exists, so these compare against 237.4's recorded numbers.
  Go's counterpart (a goroutine per actor, a buffered channel as its mailbox, the same 10 loop iterations a job)
  leaves a gap on 8 (ns a job, CPU ms for 15M jobs):

  | the 10-work round repeated | 1 | 4 | 8 |
  |---|---|---|---|
  | Nomu | 26.6 · 409 | 40.7 · 2,274 | 167 · 10,842 |
  | Go | 42.0 · 639 | 69.9 · 2,566 | 79.0 · 3,792 |

  Counters on 8 carriers, per 1,000 jobs (4 carriers in brackets): 218 mailbox schedules (4), 172 steals (2.5),
  151 patience entries (1.9), 98 wake calls (2.7). A worker's mailbox empties every four or five jobs and the
  hub's next send schedules it again, into the hub's slot, from which other carriers steal it, so the 16 workers
  run spread over every carrier. With no work the same round schedules 0.7 mailboxes per 1,000 jobs. Samples on
  8 carriers: two thirds of busy time is the workers' swap of the hub's mailbox tail (`nomuSchedActorSend`), a
  line that moves between the workers' carriers once a job.

  The cost jumps between 6 and 7 carriers, where the carriers no longer fit one of the M3 Max's clusters of 6
  performance cores (median of 5, ns a job):

  | carriers | 2 | 3 | 4 | 5 | 6 | 7 | 8 |
  |---|---|---|---|---|---|---|---|
  | Nomu | 35.2 | 41.7 | 39.2 | 52.7 | 60.7 | 136.1 | 165.3 |
  | Go | 64.1 | 62.1 | 70.0 | 73.7 | 74.3 | 76.1 | 77.7 |

  The scheduler's settings leave it where it is on 8 carriers (168–173 ns): no patience
  (`NOMU_STEAL_SHORT_NS=0`), a slot steal age of 30 or 300 µs, a 5 µs search, no deferred wake, no slot.

  The step is the reschedules. Per 1,000 jobs at 4 / 5 / 6 / 7 / 8 carriers (the counter build, one run each):
  mailboxes scheduled 11 / 15 / 52 / 154 / 192, steals 8 / 12 / 42 / 124 / 149, at 53 / 48 / 72 / 134 / 162 ns a
  job. A send is one swap, so the workers drain faster than the hub fills them, and each catch-up costs a schedule,
  a wake, a steal by another carrier and a mailbox fiber's run.

  Go stays flat for another reason: its senders wait on the hub channel's lock. A worker in Go finds its channel
  empty 0.5–0.7 times per 1,000 jobs on 4 to 8 procs (a non-blocking receive tried first), so it never parks
  mid-round. Go's runtime-lock profile on 8 procs (`GODEBUG=runtimecontentionstacks=1`) shows 7.4 s of waiting
  in a 2.3 s run, 85% of it workers' sends to the hub and 15% the hub's receives; its CPU profile is mostly the
  lock's spinning, sleeping and waking (`lock2`, `osyield`, `semasleep`, `semawakeup`). A losing sender sleeps, so
  the workers stay behind the hub, and a job costs about the lock's handoff: 62–78 ns on 2 to 8 procs.

  Tried, not kept: a drain whose mailbox empties waits for its next message (`NOMU_DRAIN_WAIT_NS`, 2 µs) while
  its carrier has nothing else to run (its slot, its own queue and the global one empty, no stop). Against
  `after-281` (interleaved, median of 5 for the repeated round, 11 for the rest; ns):

  | workload | carriers | without | with the wait |
  |---|---|---|---|
  | the 10-work round repeated | 2 / 4 / 6 / 7 / 8 | 35 / 42 / 56 / 134 / 167 | 43 / 50 / 47 / 77 / 99 |
  | `fanout_actor`, no work | 2 | 23 | 26 |
  | `pipeline_actor`, no work | 4 / 6 / 8 | 38 / 31 / 34 | 45 / 50 / 79 |
  | `pingpong_actor` | 2–8 | 14.5 | 15.7 |

  A carrier waiting in a drain stops searching, so stages queued on a busy carrier wait for it. Ending the wait
  when another carrier holds work it could take (`rtSchedWorkVisible` once a microsecond) lost the fan-out's gain
  (167 → 225 ns on 8 carriers): the hub's carrier always holds queued workers. Reading the clock before the cheap
  checks cost `pingpong_actor` 7 ns a hop, since a ping-pong ends a drain at every hop. 254.9.2 measured the same
  wait under the protocol before 281 (the pipeline on 4 and 6 carriers slower).
- **254.8** A runtime loop inlined into code that polls (found remeasuring). **Done.** `mixed_fiber` hung on 4
  carriers in two runs of seven. A player fiber stood in its preemption yield (`rtSchedYieldPreempted`), waiting
  for the scheduler lock it held itself. The white-box benchmarks (`--config=rt_prelude`) call `rtSchedLock`, and
  the SSAIR inliner put `rtSchedMutexLockAt`'s wait loop into the player; codegen gives every loop header of a
  function that polls a poll, the inlined wait loop's too. The poll ran after the exchange that took the lock,
  the monitor had asked the player to yield, and the yield takes the lock. Runtime-subset code never polls on its
  own (`noSafepoint`), so the fault is the inlining: a runtime-subset callee with a loop now stays a call from a
  caller that polls (`Inline`, `InliningTests`). Ordinary programs never inline runtime code; only the white-box
  configurations prepend it. The benchmarks' lock calls are calls again, a few ns a hop.
- **254.9** Short work across carriers. Open. Four carriers lead Go on the fan-out and the pipeline; eight fall
  behind it. After 254.2, on a quiet machine (`tools/pingpong.py`, best of 7, ns):

  | benchmark | 1 | 2 | 4 | 8 | Go 1 | Go 2 | Go 4 | Go 8 |
  |---|---:|---:|---:|---:|---:|---:|---:|---:|
  | `pingpong_channel` (`go chan`) | 44.4 | 54.5 | 54.4 | 54.4 | 84.7 | 86.5 | 99.4 | 94.5 |
  | `stream_channel` | 20.5 | 21.8 | 24.6 | 33.2 | 21.1 | 27.1 | 29.2 | 29.7 |
  | `fanin_channel` | 20.6 | 45.5 | 60.9 | 78.1 | 21.0 | 31.9 | 54.4 | 57.2 |
  | `fanout_actor`, no work | 28.1 | 31.1 | 40.8 | 107.9 | 37.2 | 63.5 | 65.5 | 83.7 |
  | `pipeline_actor`, no work | 87.0 | 86.8 | 72.8 | 197.8 | 163.3 | 118.3 | 103.7 | 102.1 |

  `forkjoin_fiber` with no work: 357 ns a fiber on 4 carriers, 564–692 on 8. 254.7 is one instance.

  The topology is not the cause. This machine's 12 performance cores sit in two clusters of 6 (an M3 Max), but
  the pipeline slows step by step from 5 carriers on, with no jump where 7 carriers cross clusters
  (`pipeline_actor` with no work at 4 / 5 / 6 / 7 / 8 carriers: 72 / 123 / 217 / 226 / 298 ns; Go flat at about
  100).

  - **254.9.1** One searcher. **Done.** Counters on the pipeline's no-work round on 8
    carriers: with slot steals turned off (`NOMU_SLOT_STEAL_NS=1000000000`) every stage stays on one carrier, yet
    a run took 3.3–4.5 ms against 2.1 on one carrier, with about 700 wakes a run and every woken carrier giving up
    its 20 µs search having found nothing; 700 searches of 20 µs in 3.5 ms means about five carriers searched at
    once. The search flag (sched+328) let them: a carrier leaving its sleep took up the search whenever the flag
    was raised, whoever raised it, so several searched under one flag, the first to give up lowered it while the
    rest went on, and the next readying woke another. Now a waker grants the search (0 → 1), the first carrier
    leaving its sleep claims it (1 → 2), and only the searcher lowers it. The same counts after: about 160 wakes
    a run, one search per wake. With one searcher most idle carriers sleep, so a readying finds a sleeper more
    often and tried its swap on the flag at every handoff; a failed swap still takes the line, and
    `pingpong_fiber` on 4 carriers went 17 → 37 ns. The wake now reads the flag before its swap. Against the
    compiler before, on a quiet machine (interleaved, median of 7; 15 for `pingpong_fiber` on 2–6 carriers and
    `fanin_channel` on 2; ns, CPU ms):

    | workload, carriers | before | one searcher |
    |---|---|---|
    | `pingpong_fiber`, 4 / 6 / 8 | 12.8 / 14.5 / 32.2 ns, 103 / 173 / 487 ms | 14.5 / 14.6 / 14.6 ns, 63 / 64 / 64 ms |
    | `stream_channel`, 4 / 8 | 25.2 / 33.6 ns, 346 / 580 ms | 24.7 / 25.7 ns, 191 / 200 ms |
    | `fanin_channel`, 2 / 8 | 41.6 / 79.6 ns, 329 / 1,134 ms | 43.0 / 71.0 ns, 340 / 880 ms |

    `stream_channel` on 8 carriers now beats Go (29.7). `pingpong_fiber` on 4 carriers pays 1.7 ns a hop for 40%
    less CPU; the cause is unmeasured.
    `pipeline_actor` with no work on 8 carriers is bimodal in both builds (one run of 7 rounds: 149 against 292 ns;
    15 rounds: 304 against 314). Every other workload and carrier count is even. The full suite tier passes with
    three repeats.
  - **254.9.2** Zero-work stages spread across carriers. **Done** by [281](281-mailbox-cache-lines.md). With slot
    steals on, the pipeline's no-work round on 8 carriers took 1,300–1,800 slot steals of stage mailboxes a run
    after 254.9.1 (2,300–3,000 before). A stolen stage drains faster than its upstream fills it, so its mailbox empties and the next send schedules it into the
    sender's slot again (4,000–10,000 schedules a run against 18 on one carrier, where one mailbox fiber drains
    each stage's 20,000 messages in turn); run time follows the steals (4 carriers: 111 steals 1.7 ms, 2,466 steals
    5.7 ms). A mailbox fiber draining one mailbox after another never switches, so its carrier's slot age never
    resets and each new mailbox in its slot is stealable at once. Tried: the slot steal age at 30 µs (no change)
    and 300 µs (238 against 318 ns on 8 carriers, 4 carriers worse); patience over slots as well
    (`NOMU_PATIENCE_SLOTS`, not kept), which changed nothing, since most stolen drains run past 1 µs; the
    active-drains counter (sched+96) on a line of its own, no change.

    The moves are a symptom; the cost is each message crossing carriers. Tried, none kept:
    - A mailbox taken from the slot by a drain chain counted as a switch, so the slot age starts again: no change
      (306 against 317 ns on 8 carriers). A stage's successor enters the slot during the stage's own drain,
      before any chain.
    - A drain whose mailbox empties waits up to a few µs for its next message while its carrier has nothing
      else: on 8 carriers steals fell from 2,000–2,900 to 150–230 a run, schedules from 7,400–12,000 to
      340–875, wakes from about 1,000 to 50–165, and the time stayed at 230–400 ns; 4 and 6 carriers got
      slower (75 → 101, 99 → 126).
    - Message slots of 128 bytes on lines of their own, and gaps in memory between the stages: no change.
    - Slot steals off (`NOMU_SLOT_STEAL_NS=1000000000`): no work on 8 carriers 105–115 ns, but the rounds
      with work run serially (1,000 ns of work: 7,700 against 1,150 ns an item).

    On 8 carriers the run keeps 4.8 cores busy at about 130 ns of CPU per message (1 carrier 9, 4 carriers
    29). Go on 8 procs spreads its pipeline as far (4.8 cores busy) at 91 ns an item and about 48 ns of CPU
    a hop. Samples put Nomu's stalls on the cache lines a message moves: the next stage's mailbox at the send
    (its mailbox pointer and the swap into its tail), the incoming message at its free, the mailbox head at the
    pop, and the previous message's link. Go's buffered channel is a ring of 8-byte values, so a line carries
    16 of them.
    The mailbox work moved to [281](281-mailbox-cache-lines.md). Its drain takes the whole queue at once, so the
    mailbox's line moves once a batch (281.1), and the mailbox's words sit on lines no other object shares
    (281.2); the pipeline's no-work round on 8 carriers runs 29 ns an item against Go's 98 (281.4).
  - **254.9.3** What remains after 281. Open. Remeasured (`tools/pingpong.py`, best of 14, about one core busy
    elsewhere; the actor rows with 281's compiler, best of 21; ns):

    | benchmark | 1 | 2 | 4 | 8 | Go 1 | Go 2 | Go 4 | Go 8 |
    |---|---:|---:|---:|---:|---:|---:|---:|---:|
    | `pingpong_channel` (`go chan`) | 44.7 | 54.1 | 54.5 | 54.2 | 81.2 | 85.0 | 101.9 | 103.1 |
    | `stream_channel` | 20.4 | 21.8 | 23.9 | 25.3 | 20.7 | 27.3 | 28.1 | 27.0 |
    | `fanin_channel` | 21.1 | 45.0 | 62.7 | 68.3 | 20.8 | 32.0 | 56.2 | 58.4 |
    | `fanout_actor`, no work | 26.4 | 21.5 | 31.8 | 73.0 | 38.6 | 61.7 | 67.2 | 78.6 |
    | `pipeline_actor`, no work | 83.7 | 47.8 | 30.4 | 28.6 | 172.8 | 122.6 | 104.1 | 97.5 |

    One gap to Go remains: `fanin_channel` on 2, 4 and 8 carriers (41%, 12%, 17% slower). Its cause is
    unmeasured; 254.6 (contended runtime locks, the fan-in's channel lock among them) is where to start. It has
    no step where the carriers leave one cluster, unlike 254.7's (median of 5, ns a value, 2 / 4 / 5 / 6 / 7 / 8
    carriers: 54.4 / 71.2 / 75.5 / 76.6 / 78.1 / 78.5; Go 36 / 57 / 60 / 59 / 59 / 59).

    The scheduling matches Go's. Counters (a temporary build; per 1,000 values, the median of 3 runs) against Go's
    execution trace of the same program (1M values), at 2 / 4 / 8 carriers or procs:

    | | Nomu | Go |
    |---|---|---|
    | receiver parks | 9.6 / 10.2 / 10.0 | 14.7 / 14.0 / 14.0 |
    | sender parks | 41 / 47 / 49 | 32 / 30 / 29 |
    | receiver, wake to run (mean) | 1.1 / 1.9 / 1.9 µs | 1.2 / 1.9 / 2.0 µs |
    | sender, wake to run (mean) | 3.5 / 3.5 / 3.4 µs | 3.2 / 3.3 / 3.2 µs |

    The receiver sits parked or waiting for a carrier about half the time in both. A woken sender waits out about
    the slot's steal age (3 µs) in Nomu and a similar time in Go; shortening the steal age to 1 µs or 0.3 µs made
    the fan-in slower (2 carriers 48 → 58, 87 ns), and turning off the slot or the deferred wake changed nothing.
    So the gap is in what each value costs while contended: the channel lock's handoffs and sleeps (254.6), and
    half again as many sender parks and wakes as Go's (a sender sends about 21 values a run against Go's 34).

## Refs

[235](235-scheduler-run-queues.md) (the run queues, and the measurements these steps come from);
[236](236-fiber-preemption.md) (polls and preemption, which 254.3 depends on);
[237](237-handoff-primitives.md) (direct switches, which may close part of 254.1 and 254.2);
[250](250-fiber-task-surface.md) (`Task`, `select`, the fiber record); [104](104-fiber-stack-strategy.md) (stacks);
`src/stdlib/runtime/scheduler.nomu` (`rtSchedFind`, `rtSchedRun`, `rtSchedSteal`, `rtRunqSteal`, `rtSchedWake`);
`tools/schedbench.py`; `tools/pingpong.py`.
