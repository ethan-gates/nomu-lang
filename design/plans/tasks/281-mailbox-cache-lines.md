# Actor mailboxes: fewer cache lines per message

**Avenue:** Risk (the "better than Go" concurrency thesis) · **Type/Lifecycle:** `perf · done` · **Size:** M ·
**Status:** done — 281.1 (the drain takes the whole queue at once), 281.2 (the mailbox's words on lines of their own) and 281.4 (remeasured against Go) done; 281.3 (line-sized message slots) measured and not kept · **Source:** [254](254-scheduler-performance.md).9.2

## What

A message sent to an actor drained on another carrier moves more cache lines than it needs. The mailbox's head
and tail share a line, and both change at every message: a send swaps the tail, a pop writes the head, so the line
crosses between the two cores at each message, even with a backlog queued. A send also writes the previous
message's link, which the receiving core may already hold. With the message itself, a message costs about four to
six line transfers; Go's buffered channel costs about two (its lock's line, there and back) plus a sixteenth of a
line for an 8-byte value in its ring.

## Why

254.9.2 traced the pipeline's no-work round on 8 carriers (`pipeline_actor`) to it. Spread over 8 carriers the
pipeline keeps 4.8 cores busy at about 130 ns of CPU per message, against 9 on one carrier; Go on 8 procs spreads
as far at about 48 ns a hop and 91 ns an item, against Nomu's 250–300. Keeping stages from spreading is no answer:
with slot steals off, the rounds with work run serially (7,700 against 1,150 ns an item at 1,000 ns of work).
Every send across carriers pays the same cost, so the fan-out and server workloads gain too.

## Steps

- **281.1** Batch take. **Done.** Senders keep Vyukov's queue (swap the tail, link the old tail to the new
  message, or set the head when the queue was empty). The drainer takes the whole queue at once: it takes the
  head, swaps the tail to null, marks the last message (`rtMailboxEnd` in its next word), and runs the batch from
  its own frame, following the links (`nomuSchedMailboxTake`, `nomu_actor_drain`). The mailbox line moves once a
  batch; with a backlog a message moves its own line and its sender's link. A wake for a mailbox waiting in the
  carrier's slot is checked once a batch. Codegen's drain loop changed; the mailbox keeps its size and layout.

  Four designs measured (interleaved, median of 7 or 11; ns an item or job):

  | design | pipeline, no work, 8 | fan-out, no work, 1 / 8 | fan-out, 100 ns, 4 / 8 | `pingpong_actor` |
  |---|---|---|---|---|
  | before (head moved at every pop) | 267–334 | 31 / 108–114 | 61–66 / 148–168 | 13.9 |
  | a stack: senders push with a compare-and-swap, the drain swaps it all and reverses it | 101–116 | 33–35 / 160–178 | 90–93 / 190–200 | 13.8 |
  | the queue, the drain keeping its place in its own frame and closing the queue at its last message | 147–199 | 29 / 100–103 | 57–62 / 120 | 14.7 |
  | the queue taken whole, with a wake check before every message | 170–176 | 28 / 97 | 58–60 / 111 | 14.4 |
  | the queue taken whole, a wake check once a batch (kept) | 98–131 | 28 / 97 | 52–53 / 111–118 | 14.3 |

  The stack lost fan-out: 16 workers' compare-and-swaps on the hub's top retried, and reversing batches of
  thousands of replies walked them twice (one carrier 31 → 34). Keeping its place left the drain closing and
  reopening the queue at every message once it caught up with its sender, about three moves of the mailbox line a
  message. A wake before every message woke a carrier for each pipeline stage, whose successor waits in the slot
  through the stage's drain, and spread the stages.

  The kept design against the compiler before, every `tools/schedbench.py` workload (median of 7): pipeline with
  no work 95 / 131 / 78 / 267 → 84 / 69 / 56 / 99 ns at 1 / 2 / 4 / 8 carriers, 100 ns of work on 8 409 → 261,
  1,000 ns on 8 1,274 → 1,041, CPU on 8 243 → 172 ms; fan-out 10 ns jobs on 8 155 → 105, 100 ns jobs 66 / 168 →
  52 / 111 on 4 / 8; `pingpong_actor` 13.9 → 14.3 ns a hop on every carrier count; the fiber and channel
  workloads even. The suite passes: the fast tier, and the full tier three times (4,305 cases).
- **281.2** The mailbox's words on a line of their own. **Done.** Codegen allocates a mailbox right after its
  actor, so an actor whose handler writes its fields took back, at every message, the line its senders swap the
  tail on. The mailbox's words now sit 128 bytes from either end of a 280-byte object (head 128, tail 136,
  scheduled 144, sched_next 152); allocation is 8-byte aligned, so no line holding them holds another object. An
  actor costs 240 bytes more.

  Found with padded copies of the fan-out's no-work round, repeated 100 times on 8 carriers (190 ns a job, median
  of 5): the hub's fields padded away from its mailbox, 78; the workers padded, 181; the hub's mailbox pointer
  padded away from its fields, 196. Against 281.1 (interleaved, median of 7; ns a job or item):

  | workload | carriers | 281.1 | 281.2 |
  |---|---|---|---|
  | `fanout_actor`, no work | 2 / 4 / 8 | 27.4 / 40.4 / 100.4 | 23.2 / 32.9 / 74.1 |
  | `fanout_actor`, 10 ns jobs | 8 | 110.1 | 84.8 |
  | `fanout_actor`, 100 ns jobs | 4 / 8 | 52.8 / 109.7 | 44.2 / 84.7 |
  | the fan-out's no-work round repeated | 8 | 182.6, 4,511 ms CPU | 76.9, 2,527 ms CPU |
  | `pipeline_actor`, no work | 2 / 4 / 8 | 72.2 / 61.8 / 153.4 | 53.0 / 38.2 / 29.9 |
  | `pipeline_actor`, 1,000 ns stages | 8 | 1,051 | 893 |
  | `pingpong_actor` | 1–8 | 14.3 | 14.3 |

  The fan-out's 1,000 and 10,000 ns jobs and every one-carrier round are even. The pipeline's 100 ns round on 8
  carriers is bimodal in both builds (281.2's median 151 in one run of 7, 276 in another). Samples of the repeated
  fan-out on 8 carriers after: most busy time is the workers' swap of the hub's tail, sixteen senders on one
  word, as Go's senders meet on its channel's lock. The suite passes: the fast tier, and the full tier three
  times (4,305 cases).
- **281.3** Messages within one line each. Measured, not kept. Messages of up to 128 bytes in 128-byte slots,
  and the slab's header on a line of its own, on top of 281.2 (interleaved, median of 7): `fanout_actor` with no
  work 30.1 → 35.9 ns on 1 carrier and 77.0 → 84.9 on 8, `pipeline_actor` with no work 51.5 → 63.3 on 2
  carriers, the rest even. The pool's own code (taking and freeing slots) was about 3% of the fan-out's busy
  samples on 8 carriers. Line-sized slots changed nothing under the protocol before 281.1 either (254.9.2).
- **281.4** Remeasure against Go. **Done.** `tools/pingpong.py` with 281's compiler, best of 21 (three runs of
  7, which agree within a few ns); ns an item, job or hop:

  | benchmark | 1 | 2 | 4 | 8 | Go 1 | Go 2 | Go 4 | Go 8 |
  |---|---:|---:|---:|---:|---:|---:|---:|---:|
  | `pipeline_actor`, no work | 83.7 | 47.8 | 30.4 | 28.6 | 172.8 | 122.6 | 104.1 | 97.5 |
  | `fanout_actor`, no work | 26.4 | 21.5 | 31.8 | 73.0 | 38.6 | 61.7 | 67.2 | 78.6 |
  | `pingpong_actor` (`go mailbox`) | 14.1 | 14.2 | 14.2 | 14.0 | 86.7 | 89.8 | 106.8 | 107.2 |

  Every actor workload leads Go at every carrier count. On 8 carriers, against 254.9's table, the pipeline went
  197.8 → 28.6 and the fan-out 107.9 → 73.0. With 281.1 alone (two runs of 7) they were 81.2 and 91.4, the
  fan-out 10% behind Go. 254.9.2 closes on this.

## Refs

[254](254-scheduler-performance.md).9.2; [261](261-actor-follow-ups.md) (the message pool); `runtime/scheduler.nomu`
(the mailbox ABI with codegen, `nomuSchedActorSend`, `nomuSchedMailboxTake`); `runtime/msgpool.nomu`;
`LLVMGenActor.swift` (the drain loop and thunks); `design/internals/runtime.md`.
