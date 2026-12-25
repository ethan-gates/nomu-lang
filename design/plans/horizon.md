# Near-horizon — the active epics

Each goal is an **epic** drawn as a dependency tree: the **end goal is the root**, and each node's children
are its open prerequisites. Work **leaves-first** — a leaf is ready to start, `◀ next` marks the next
action, and the root is what it all adds up to. Siblings are independent of each other; a coupling that is
not a hard prerequisite is noted inline. Identity numbers point into [`tasks.md`](tasks.md), which carries the
detail and status; this doc carries only the goals and their order. Everything not on an epic here is
parallel/cheap work tracked in `tasks.md`.

Two epics are live. **The LXR epic (self-hosted GC + runtime) is the active priority.** The runtime is the Nomu
scheduler and collector over the asm floor (context switch and fiber init). The **modules build-out** sits beneath the benchmark, which needs
programs large enough to be meaningful and the perf-affecting module capabilities real: build graph granularity
for dev-productivity, then the perf-relevant capabilities (cross-module generics residuals, cross-module
inlining). The benchmark against Go and Swift sits above that, when the language is complete.
The stdlib epic (strings) has only independent follow-ons left.

---

## The LXR epic — self-hosted GC + runtime

**End goal:** a hand-rolled [LXR](tasks/127-lxr-collector.md) collector running inside a runtime — GC and
scheduler — written in Nomu itself ([128](tasks/128-self-hosting-runtime.md)): no Rust/MMTk/C, a tiny
binary whose runtime inlines into user code through the same backend. The differentiator behind "faster
and smaller than Go and Swift."

**Order rule:** self-hosting is a *location* change (MMTk/Rust → Nomu); LXR is an *algorithm* change
(GenImmix → RC-hybrid). Hold the algorithm constant while moving location, then hold location constant
while changing the algorithm — so the two unknowns never multiply. The location change is done on GenImmix:
no C remains under the runtime. (223's blocker 6, the asm floor moving into the runtime's object, serves only
[192](tasks/192-bazel-friendliness.md), off this chain.)

```
127  LXR — RC-primary reclamation, on Immix backing; then the GenImmix–LXR comparison   ◀ end goal
└── benchmark against Go and Swift, on GenImmix (when the language is complete)
    │   Language functionality first, in this order:
    ├── 117  `for … in` and ranges — 117.1 done: the prelude's `Iterator`/`Sequence`, `a..<b`, `for x in e`, the
    │   │    contract, array loops leaving the array unshared; 117.1.5 moved to 182 (range loops inline across
    │   │    modules in release); 117.2 done (a loop's array writes skip the copy-on-write test; count loads leave
    │   │    write loops; uncounted loops strip-mined on their variable; a loop reading a string's bytes too, 117.2.6);
    │   │    117.3 done (re-measured: range and array loops miss their `while`'s speed, `sum` 7×); 117.4 done
    │   │    (`for` loops at their `while`'s speed: 117.4.2 by 285, 117.4.4 no barrier on a frame address,
    │   │    117.4.1 and 117.4.3 known-constructor threading in SSAIR). **Done**
    │   └── 285  struct and enum values as scalars in the egress's LLVM IR — done: block parameters as scalars,
    │            loads and stores field by field, range facts on loads (range loop 109 → 15 ms, its `while`'s;
    │            `for x in a` 110 → 82, the rest 117.4.4's); B′'s rest: 287 done (the egress holds values as their
    │            scalars, and `!nonnull` on references); 286 (parameters as scalars): 286.1 found nothing reads
    │            the facts a split gives, so it waits on 292 (strip mining a loop whose trip count divides,
    │            done), then 290 (local linkage; 290.1 done, Richards −14%) ◀ next, then 291 (`noalias` fresh
    │            allocations);
    │            288 (channel programs under stack moves, a bug from before 287) found on the way, done: the entry
    │            stack check was placed above a fiber's environment becoming managed; 289 (zero-sized fields) from it
    ├── 194  GC frame metadata — built (247); open: 244, 194.1 verification, 194.2–194.3
    ├── 276  copy-on-write collections — 276.1 agreed, 276.2–276.8 built (value arrays, marking, moves, lending, mutating calls on elements and their window, the collector restoring uniqueness, arrays crossing fibers, the copy lint and the copy report); 276.9–276.10 in the performance phase
    ├── 269  generic language features — done: a method's own type parameters (269.1), operators as requirements
    │   │    (269.3), static type-argument inference (269.4); associated types moved to 118
    │   └── 274  operators as functions — done (274.1–274.6), operators as requirements with it; `Hashable` moved to 124
    │   Then the performance work:
    ├── 254  scheduler performance (paused while the language is built out) — one-carrier cost closed by 237,
    │        fan-in done (steal patience), one searcher at a time done, zero-work stages done by 281; open: 254.6
    │        (contended runtime locks), 254.4 (switch follow-ups from 250), 254.7 (small jobs spreading, from 237),
    │        254.9.3 (fan-in on 2–8 carriers trails Go)
    ├── 281  actor mailboxes: fewer cache lines per message (from 254.9.2) — done: every actor workload leads Go at
    │        every carrier count (pipeline on 8 carriers 29 ns against Go's 98, fan-out 73 against 79)
    ├── 268  compiled-once performance — a benchmark set first, then the dictionary, buffers and barriers
    ├── 182  cross-module inlining & inlinable stdlib — done: a range loop in an importing module matches its
    │        `while` (384 against 383 ms, 893 before); the `bytes` kernel 124 → 65 ms with 117.2.6; the runtime calls the egress
    │        inserts moved to 284 (measurement-gated)
    └── 217  build graph granularity — sliced keys, scheduler (staged jobs deferred)  (dev-productivity)
```

**Where we are:** [237](tasks/237-handoff-primitives.md) (handoffs in the runtime) is done: a fiber hop on 8
carriers takes 28 ns (65 before) and a channel hop 58 ns at a tenth of the CPU, and the design is in
`runtime.md` §1.1. [194](tasks/194-gc-frame-metadata.md)'s implementation is done: [247](tasks/247-frame-table.md)'s frame
table, written at code generation, lets the linker strip unused functions with stops, which halves binaries
(binary_tree 350 → 179 KB). [262](tasks/262-collector-gaps.md) (collector
gaps) is done: binary-trees at depth 21 runs in about 2.2 s at a 315 MiB peak against Go's 5.0 s and 224 MB;
Richards runs about 510 ms against Go's 486. 262 compared compilers through [257](tasks/257-toolchain-version-manager.md)'s snapshots. The stack policies (growth,
starting sizes, shrinking, pool sizes) wait in [258](tasks/258-runtime-policy-tuning.md) for real programs to
tune against, and the libc-or-own choices in [259](tasks/259-libc-or-own-per-routine.md).

**Order of the next run:** language functionality before performance work, so the benchmark measures the
language as designed and tuning is not redone after features land. Functionality:
[276](tasks/276-copy-on-write-collections.md) (copy-on-write collections) first, since it changes what assignment
does for collections; [123](tasks/123-move-semantics.md) (move semantics) ended in a no-go on ownership annotations,
which led to it. Then [274](tasks/274-operators-as-functions.md) and [269](tasks/269-generic-language-features.md) (both
done). [118](tasks/118-associated-types.md) (associated types) is done, every step; [117](tasks/117-loop-improvements.md).1
(`for … in`) builds on it and is done: the iteration protocol, `a..<b` and `for x in e`; range loops across modules
went to [182](tasks/182-cross-module-inlining.md), now done. 117.3's re-measure found `for` loops well behind their
`while`s, which 117.4 fixes. [285](tasks/285-scalar-aggregates.md) (struct and enum values as scalars in the LLVM
IR) is done and brought the range loop to its `while`'s speed; 117.4.4 (no barrier on a frame address) brought the
array loop to it too, and known-constructor threading (117.4.3) the range loops whose bodies hold loops. 117 is
done. Performance: [254](tasks/254-scheduler-performance.md),
which tunes the paths preemption and 237 changed, then
[268](tasks/268-compiled-once-performance.md). All come before the benchmark against Go and Swift.
[273](tasks/273-iteration-speed.md) (iteration speed) is done: `--select collector` runs the suite's collector
cases and legs in about a minute, and `tools/gcbench.py` compares collector variants.
[194](tasks/194-gc-frame-metadata.md) keeps 244 and its after-implementation work (194.1–194.3) open.
[217](tasks/217-build-graph-granularity.md)'s remaining design (the slice's closure, the header format and
hash, per-declaration keys on direct dependencies) is paused. [265](tasks/265-compiler-dev-loop.md).3, a
checked-in A/B benchmark runner, would serve every measurement on this chain. Off this chain:
[204](tasks/204-yaml-parser-upgrades.md) (YAML parser upgrades), [205](tasks/205-config-upgrades.md)
(configuration upgrades), 176.4 (the escape-promotion placement route) with
[148](tasks/148-ssair-optimizer-tier.md) / [179](tasks/179-value-level-gc-classification.md), and
[275](tasks/275-higher-order-functions.md)'s implementation (its design is done): higher-order functions add no
test of the core hypothesis, so they wait until after the benchmark.

**What the benchmark needs from the language.** The goal is a language complete enough to benchmark against
Go and Swift, with results that reflect the language, compiler, scheduling and memory as designed, and not
gaps in them. Collecting legs on the Nomu collector (allocation stress, small nurseries) and
the collection counts the suite reads from the collector report carry the GC cross-check. **The modules build-out sits on the LXR chain** because its
purpose is a meaningful benchmark. It gates the benchmark two
ways:

- **Dev-productivity** — [217](tasks/217-build-graph-granularity.md) (keys over what a compile reads, a
  scheduler). It makes building and iterating large programs bearable.
- **Perf-accuracy** — [171](tasks/171-modules-cleanup.md) (cross-module generics residuals, now in
  [268](tasks/268-compiled-once-performance.md) and [269](tasks/269-generic-language-features.md)) and
  [182](tasks/182-cross-module-inlining.md) (cross-module inlining + inlinable stdlib, done), and
  [285](tasks/285-scalar-aggregates.md) (struct and enum values as scalars, so `for x in a` vectorizes), with
  [286](tasks/286-scalar-parameters.md) and [287](tasks/287-egress-value-explosion.md) completing it. They change
  performance enough that a benchmark taken before them would mislead.

Remote-workspace builds, [189](tasks/189-multi-remote-workspace-builds.md) (registries, version resolution,
lockfile), stay off the chain as the last packaging rung; the benchmark does not need them.

---

## The stdlib epic — production-grade strings

**End goal:** a real stdlib [`String`](tasks/121-string-utf8-model.md) — UTF-8, value semantics,
small-string optimization, zero-copy literals — retiring the leaking C-primitive builtin. A hand-rolled
16-byte bit-stealing struct with 15-byte SSO and a moving heap buffer.

What remains extends 121's `String`; none of it blocks anything else:

```
String follow-ons
├── 185  Substring — zero-copy span (design decided)
│        couples with 184, 183, 117
├── 184  Unicode views — scalar / grapheme / normalization
│        couples with 117; serves 163
├── 183  precondition + bounds-check insertion — the checked String.byte(at:)
│        complements 117
├── 117  loop improvements: for … in, iteration, loops that keep a bounds check
│   └── 120  stdlib core — iterator/sequence interface, String↔Array<UInt8> interop
│       └── 115  error handling — the Result-returning I/O half of 120
├── 276  copy-on-write collections — on the LXR chain above
└── 163  manifest/YAML parser (the motivating consumer)
```

Task docs: [185](tasks/185-substring.md), [184](tasks/184-string-unicode-views.md),
[183](tasks/183-precondition-bounds-checks.md), [117](tasks/117-loop-improvements.md),
[120](tasks/120-stdlib-core.md), [115](tasks/115-error-handling.md), [276](tasks/276-copy-on-write-collections.md),
[163](tasks/163-manifest-yaml.md).
