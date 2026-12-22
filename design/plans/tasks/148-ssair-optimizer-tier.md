# 148 · SSAIR optimizer tier

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · mostly-shipped`
· **Size:** L · **Status:** tier **built** (M7, 2026-08-24); the `148.x` sub-items below are the open
tail plus the shipped/terminal record · **Source:** dissolved from `ssair-backlog.md` (2026-08-25)

The mid-level optimizer tier: **SSAIR** (a lower control-flow-explicit SSA IR) plus the
language-aware passes that run on it. The tier itself shipped; this task holds its sub-item backlog
at `148.x` granularity — passes, analyses, IR/infra, validation. The as-built design + decisions
live in `../../internals/ssair.md` + `../../internals/memory-model.md` §6.1; cross-cutting
language/feature deferrals live in the [task index](../tasks.md). The `[§7.x]` tags are the
(retired) `m7-spec` milestone-phase labels, kept as historical provenance; `[new]` items were first
raised here.

**Tagging:** `[size · status]` — size ∈ {S, M, L}; status ∈ {shipped, next, deferred, evaluate}.

**Guiding principle (keep the backlog disciplined).** The tier earns its keep on **language-aware wins
LLVM cannot see**: un-heaping a GC allocation, devirtualizing a witness-table dispatch, eliminating a
Nomu bounds check, specializing on Nomu type info. Resist re-implementing LLVM's own scalar
optimizations (plain GVN/LICM/DCE/constant-folding) unless there is a language-aware reason LLVM can't
reach — otherwise it is duplicated maintenance for no marginal win. When in doubt, measure the residual
LLVM leaves (`NOMU_DUMP_LLVM` → `.post.ll`) before adding a pass.

---

## 148.1 · Escape analysis & promotion (§7.3)

- **Interprocedural EA lift — promotion reads the summary** `[M · next]` `[§7.3]` (absorbs the former
  164.5) — the conservative "any call argument escapes" rule is the broadest limiter. The **per-function
  escape summary** is built and now **published**: the Level-1 floor ([169](169-interprocedural-escape-summary.md),
  on the 166 graph + 168 engine) is computed per definition, serialized into the `.nmi` perf section, and
  cross-module seeded across the import boundary ([164](164-formal-inference-stage.md) complete). What
  remains — formerly 164.5 — is **consuming** it in codegen: wire `StackPromotion` (provider injectable
  since [165.2](165-midend-pipeline-prefactor.md)) to read the stored interprocedural summary instead of
  recomputing intraprocedurally, gated by the GC-stress suite. **Depends on
  [202](202-one-inference-phase.md)**, which computes the escape results once into the fact store; today
  codegen's copy is computed without dependency results and read by nothing. The wiring is thin (the per-instance summary
  shares `computeEscapeSummaries`'s `external:` parameter); the blocker is the placement mechanism below,
  since the promotions the summary adds are exactly the ones that trip I4 + the addrspace wall. A
  **post-inline EA re-run** (inline already runs; promote again after so EA/scalar-promotion reach across
  the inlined call boundary) is the independent, no-new-machinery slice that lands without the placement
  mechanism. Highest-reach EA item; compounds with scalar promotion (§7.3.1).
  - **The addrspace-across-calls obstacle — placement mechanism owned by [179](179-value-level-gc-classification.md).**
    The incremental win from the summary is promoting an `alloc` that only reaches a callee that does not
    escape it (the `escape_nonleaf` / `sink(g)` shape). Landing that trips two things: **I4** (the
    verifier's oracle is the *faithful* intraprocedural query, which escapes every call argument), and the
    **addrspace wall** — a promoted `stackAlloc` is `addrspace(0)`, the callee's reference parameter is
    `addrspace(1)`, and no `addrspacecast` survives a safepoint in either direction. The `Inline` pass
    already runs before promotion, so the inlinable callees are covered by faithful EA alone; the
    promotions the summary *adds* are the non-inlined (recursive / large / cross-module `.nmi`) calls that
    hit the wall. [179 value-level GC classification](179-value-level-gc-classification.md) dissolves that
    wall at the source — it repurposes `addrspace(1)` to "may be a managed reference," so a stack-promoted
    object crosses a non-inlined call with one stable ABI type, and the collector pins-and-traces a root
    whose address lies in a stack frame (reusing [176 §176.3](176-shaped-gc-roots.md)'s frame-root
    field-map). Consuming the summary here (phase 179.5) depends on 179 landing; I4 is re-expressed against
    the precise contract as part of that work. The inference track this was parked behind
    ([164](164-formal-inference-stage.md)) is done.
- **Scalar promotion — in-place field mutation of a φ value** `[M · deferred]` `[§7.3.1 A1]` — a
  loop-carried object *both* reassigned to fresh *and* mutated in place needs field-level joins (full
  per-field mem2reg). Rare pattern; bails to heap today (sound).
- **Scalar promotion — wider field types** `[S–L · deferred]` `[§7.3.1 A2]` — v1 threads scalar +
  class/actor-reference fields. **Reference-like fields** (`String` / existential `any I` / closure /
  array-handle) are each a single `p1` pointer → a safe `p1` φ like a class ref; widening to them is
  **S** once each representation is confirmed one managed pointer. **By-value struct/enum fields** are
  the hard case (an FCA φ across the safepoint, I10) — **L**, stays deferred. Guarded by
  `isFieldPromotable`.
- **Scalar promotion — trivial-param elimination** `[S · deferred]` `[§7.3.1 A3]` — a loop-invariant
  field φ (e.g. `y` in `carried`). LLVM folds it at `-O`; marginal extra root at `-O0`. Pairs with the
  shared-Braun-engine extraction (§148.6).
- **Closure-env promotion** `[M · deferred]` `[§7.3]` — a non-escaping closure env stays heap (the `p1`
  env-param addrspace wall; the env crosses a call boundary to the lifted `clo:N`, so it is not a simple
  loop-carried φ). Candidate approach: scalarize captures, or thread the env addr0.
- **Spawn-env promotion** `[M · deferred]` `[§7.3]` — unsound as built (crosses the fiber boundary as a
  runtime-held root); needs the egress to copy env into fiber-owned storage.
- **Stored-into-local / nested-object promotion** `[M · deferred]` `[166.4]` — consume the precise escape
  query ([166](166-points-to-graph.md), `NOMU_PTG_PRECISE`): a class object written into a non-escaping
  local object's field, and a loop-carried object flowing into a non-escaping block parameter, are
  provably non-escaping and promotable, but promoting them today trips **I4** — a `stackAlloc` stored into
  a managed field makes an `addrspace(1)` field point at an `addrspace(0)` stack slot that the statepoint
  rewriter relocates as heap. Needs SROA of the nested promoted object (so the field becomes an SSA value,
  not a stored stack pointer) and I4 re-expressed against the precise contract rather than faithful
  `escapingValues`. The analysis is ready and subset-validated; this is the transform/verifier half.
  It also covers a value placed in a struct or enum value: today both escape analyses treat a `makeStruct`
  or `makeEnum` operand as escaping (the `.aggregate` sink stays terminal in the precise query too). A
  recursive enum's box ([260](260-enum-layout.md).6, a compiler-made class holding the boxed case's payload)
  is such an operand, so it is always on the heap, even for an enum that never leaves its frame; the
  precise query would relax `.aggregate` containment as it does a local class field, and the same transform
  lets the box live on the stack.
- **Array inline / small-buffer storage** `[L · deferred]` `[§7.3, deferred stdlib]` — the real
  array-allocation lever is smallvec-style inline stack capacity + heap spill on growth, a representation
  change to `Array` that belongs with the stdlib `Array` design, not a pass. Fixed-`arrayLit` promotion
  was assessed and dropped (catches almost nothing).
- **Loop-invariant allocation hoisting + capacity pre-sizing** `[M · evaluate]` `[§7.3]` — hoist an
  allocation that is loop-invariant; pre-size a buffer grown in a counted loop. Separate later wins.

## 148.2 · Devirtualization (§7.4)

- **Cross-function devirt** `[M · deferred]` `[§7.4]` — an `any I` arriving as a function *parameter* has
  no locally-visible conformer, so it stays `witness`. Largely subsumed once the caller inlines (§148.3);
  otherwise an interprocedural conformer analysis.

## 148.3 · Inlining & specialization (§7.5)

This section is the **intra-module** inliner (the `Inline` pass, built) and its refinements. The
**cross-module** inline story — an `@inlinable`-equivalent policy, carrying inlinable bodies in the module
interface, and making the stdlib/runtime inline into clients without LTO — is
[182 cross-module inlining](182-cross-module-inlining.md), which feeds imported bodies to this pass.

- **Cost model** `[M · deferred]` `[§7.5]` — a real size/hotness heuristic beyond the fixed inst caps.
- **Calls inside a spliced body** `[S · next-when-needed]` `[new]` — the single-block splice (Phase A) inlines no
  call in the body it splices in, so `twice` calling a small `scale` inlines `twice` and leaves both `scale` calls;
  Phase B, by contrast, searches the cloned blocks again until its budget runs out. Seen through 182's imported
  bodies (`inline_imports`), where the leftover calls go to the producer's copy; the same holds within a module.
- **Value / constant specialization** `[M · deferred]` `[§7.5]` — clone a callee specialized to a
  known-value argument (the "specialization" axis mono doesn't cover — it specializes on types).
- **Dead-callee DCE** `[S · deferred]` `[§7.5]` — remove a function once all its calls inline (LLVM DCEs
  dead allocas, but the SSAIR-level dead function lingers).
- **Debug info through inlining** `[M · evaluate]` `[§7.0.6]` — inline-site DWARF records, or defer.

## 148.4 · Bounds-check elimination (§7.5 residual)

- **Dominating-redundant + constant-fold BCE** `[M · deferred]` `[§7.5]` — the retained residual:
  redundant-with-a-dominating-check (RMW / repeated same `(array, index)`), and `a[k]` with `k`+length
  statically known. Needs a dominator tree (§148.6) + light value-numbering, no loop reasoning. The
  loop-bound case is descoped in favor of `for … in` bounds-check-free-by-construction ([117](117-loop-improvements.md)).
- **Range facts that restore trip counts.** Since `+ - *` wrap in release ([122](122-numeric-semantics.md).1), LLVM
  cannot assume a loop variable's step does not wrap, and a loop such as `while h >= start { …; h = h - 1 }` has no
  trip count: no vectorizing or unrolling, and strip mining bounds it by the variable alone
  ([117](117-loop-improvements.md).2.3). A range fact often proves the step cannot wrap: a bounds check on `a[h]`
  before the step shows `0 <= h`, so `h - 1` cannot pass `Int.min`. Marking such a step as not wrapping
  (`nsw`), where the fact holds, gives LLVM the trip count back and helps every loop pass. The same facts bound a
  short loop's trip count (`insertion`'s shifting loop at most 63 iterations, `probe`'s at most the table's size), so
  strip mining could leave such a loop whole, with no chunk structure and no poll of its own: the rest of 117.2's
  gap for short loops entered often (117.2.5). Lead from 117.2.3 and 117.2.5.

## 148.5 · Classic SSA optimizations (only where language-aware)

Screen each against the guiding principle above — most plain scalar opts are LLVM's job.

- **Self-tail-call → loop** `[S · evaluate]` `[TCO]` — rewrite a function's tail call to
  itself into a back-edge with parameter reassignment (tail recursion → a loop). High-value, contained,
  the common TCO case; the tier is its natural home. (Guarantee-vs-best-effort decision is in
  [129 tail-call optimization](129-tail-call-optimization.md).)
- **Sparse conditional constant propagation (SCCP)** `[M · evaluate]` — fold constants + prune dead
  branches. Language-aware payoff is as an *enabler*: a known enum tag / constant unlocks devirt and EA
  where LLVM's later run is too late to feed the tier. Measure the enabling win before building.
- **GVN / value numbering** `[M · evaluate]` — scope narrowly to what BCE's dominating-redundant needs;
  general GVN is LLVM's job.
- **LICM (language-aware)** `[M · evaluate]` — LLVM does scalar LICM; the tier-only case is hoisting a
  loop-invariant *allocation* or barrier (overlaps §148.1). Evaluate against LLVM's residual.

- **Known-constructor threading** `[M · evaluate]` `[new]` — when a block receives an enum a predecessor built
  with `makeEnum` and tests its tag at once, branch that predecessor straight to the matching case with the payload
  (Swift SIL's `switch_enum` jump threading, GHC's case-of-known-constructor). Weighed for array `for` loops in
  117.4.2 and again in [285](285-scalar-aggregates.md) (*Spare values at a join*), which chose facts on scalars for
  loops: LLVM threads such tests itself once a block parameter is scalars and each scalar's values are stated (285.4's
  ranges, 287's `!nonnull`). Its value is to escape analysis: a `makeEnum` operand counts as escaping, so an object
  returned in an `Option` and matched at once stays on the heap; §148.1's precise query relaxing aggregate
  containment reaches the same. Rules: never thread past a loop header (its poll,
  I9); repair SSA for the case block's uses of the enum.

## 148.6 · Analysis framework & infrastructure

- **Dominator tree** `[M · next-when-needed]` — a prerequisite for BCE (dominating-redundant), LICM, and
  general dominance queries. Not yet built; the first consumer (BCE) pulls it in.
- **Analysis pass kind (side tables + explicit invalidation)** `[M · deferred]` `[§7.3]` — the pass
  manager runs transforms; the analysis-with-invalidation machinery formalizes when a second analysis
  consumer appears (EA is intraprocedural per-run today). Side tables match the M6 conservative-EA shape.
- **Alias / effect model** `[L · evaluate]` `[§7.0.6]` — added only when a pass's precision demands it;
  cost-vs-win open.
- **Shared SSA-construction (Braun) engine** `[S–M · deferred]` `[§7.3.1]` — `ScalarPromotion`
  reimplements the field-level Braun read/seal logic that `SSAIRGen` owns privately. Extract a shared,
  variable-keyed engine into `ssair` (like `remapOperands`) once a second consumer justifies it; unlocks
  trivial-param cleanup (§148.1) reuse.

## 148.7 · Verifier & correctness (§7.6.2)

- **Dedicated I9/I10 static checks** `[S · deferred]` `[§7.6.2]` — I9 safepoint coverage after
  block-merge/unroll; I10 no managed value sunk into an FCA across a safepoint. Sound-by-construction
  today (T6 exercises I9 at runtime); belt-and-suspenders for future loop-structure transforms.
- **Release-gate `verifySSAIR`** `[S · deferred]` `[§7.6.2]` — debug/assert-on, release-off (the LLVM
  `-verify` model), so `-O` compiles stop paying the per-compile self-check cost.
- **Scalar-promotion verifier checks** `[S · evaluate]` `[§7.3.1]` — an explicit check for the
  scalarized form (currently rests on I1/I3 + the `scalar-carried` GC gate).

## 148.8 · IR format, tooling, observability

- **IR hardening — versioned round-trippable SSAIR format + per-stage I/O** `[M–L · decide-early]`
  `[142]` — a durable text format + a `--start-from` counterpart to `--stop`, enabling per-stage
  unit tests and stage-as-invariant (golden IR in → expected IR out). Cheapest to set while SSAIR is
  young; flagged decide-early for M7. Cross-cut: [142 IR + pipeline hardening](142-ir-pipeline-hardening.md).
- **Per-pass firing counts** `[S · deferred]` `[§7.6.1]` — each pass reports how many sites
  it rewrote, alongside per-pass timing (the timing table already groups by phase). Gate the whole timing
  table behind a flag rather than always-on stderr.
- **CFG / SSAIR dump improvements** `[S · evaluate]` — a graph view or richer annotations beyond the flat
  textual dump; folds into IR hardening.

## 148.9 · Perf validation & benchmarks

- **Broaden `perf-tier.py` as passes land** `[S · ongoing]` `[§7.6.1]` — `micro_carried` covers
  loop-carried scalar promotion; add isolating workloads for interprocedural EA, BCE, and specialization
  when built.
- **Randomized differential (T7)** `[L · M12]` `[§7.0.5 T7]` — a generated-program fuzzer, tier-on vs off
  under forced GC — the systematic version of the T1–T3 oracles. Lightweight seed now, full harness with
  [105 concurrency hardening](105-concurrency-hardening.md).

## 148.10 · Terminal — retire the NOIR oracle (§7.7)

- **Delete `NOIRToLLVM` + forwarders + the mid-NOIR `EscapeAnalysis.swift`** `[M · terminal]` `[§7.7]` —
  the last M7 action, once every tail with differential coverage is done and the differential is green.
  `NOMU_EGRESS` and `tools/egress-diff.sh` retire with it. Nothing that still wants differential coverage
  may be outstanding when this lands.
