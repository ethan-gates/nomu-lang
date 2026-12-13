# Inference

**Status:** working draft. The home for how Nomu *infers* memory and concurrency facts — the dimensions
it computes, the shared analysis substrate (points-to/reachability graph, interprocedural summaries,
dynamic-dispatch handling), and where each fact lives. This is design reference; the inference stage is
built across [166](../plans/tasks/166-points-to-graph.md) (points-to graph),
[167](../plans/tasks/167-fact-store.md) (fact store), [168](../plans/tasks/168-scc-fixpoint-engine.md)
(SCC/fixpoint engine), and [169](../plans/tasks/169-interprocedural-escape-summary.md) (escape summary),
with [164](../plans/tasks/164-formal-inference-stage.md) integrating them (writers, emit relocation,
promotion). The exploratory origin is [`inference-dimensions.md`](../../inference-dimensions.md). The guiding bet
(CLAUDE.md): an ownership model with precision comparable to explicit ownership systems, inferred from
program structure rather than annotated.

---

## Terms

Each term is defined within the one that encloses it. "Summary" names the technique (summary-based
interprocedural analysis, §Summary and composition); what one declaration's summary records is its escape
result. In code, a result's type is still `EscapeSummary`.

- **Module inference** — the phase of one module's compile that analyzes the module's lowered code and
  determines properties of its declarations. It runs once per module, after lowering and before the
  transforms that use its output (stack promotion, and later others).
  - **Inputs:**
    - **the module's lowered code** — the module's one lowering.
    - **dependency results** — the published results (below) of the modules this module imports, read
      from their `.nmi`. Module inference reads them wherever the module calls into a dependency; without
      them such a call takes the worst case.
  - **Output: the module's inference results** — one collection per module, held in the fact store
    during the compile. A file is no unit here: a module's files share one namespace and one call graph.
    - **A declaration's results** — inference results are keyed per declaration (function, method,
      closure, type, interface requirement) by its symbol. A declaration's results hold one entry per
      analysis that applies to its kind:
      - **escape result** (functions, methods, closures) — per parameter, whether an argument passed
        there can escape; for the return, whether it is fresh, aliases a parameter, or escaped.
      - **mutating-ness** (methods) and **shareability** (types) — computed by Sema today.
      - later analyses (uniqueness, fiber locality) add entries.
    - **Published results** — the part of a module's inference results its `.nmi` carries: those of its
      public surface, one per definition; a generic definition's result is computed over its erased body.
      Published results become their consumers' dependency results.
    - **Local results** — inference results only this compile uses: those of specialized instances,
      closures and private functions, and per-value facts the transforms read.

**Recursion.** Module inference solves mutually recursive functions together (one call-graph SCC iterated
to a fixpoint, §Summary and composition); once solved, each declaration's results stand alone. Modules do
not recurse (the module graph is acyclic), so a module's dependency results are complete before its
inference runs.

**Parametric results (future shape, open).** A result may relate a function's own parameters and return
(parameter 0 flows into the return) and stay per declaration. What it cannot express today is dependence
on what a caller supplies: a closure parameter (whether `map`'s argument escapes depends on the closure),
an erased generic's conformer, a witness or indirect call in the body. These take the worst case now. A
precise result for them is parametric: it names unknowns ("escapes if the closure argument's parameter 0
escapes") that the caller fills in. It still belongs to one declaration; the escape result's shape is what
grows. §Dynamic dispatch's result slot on interface methods and function types is the start of this.

---

## Inference inventory

Every dimension Nomu infers (or plans to), with the attributes that drive the design. "Shape" is the
analysis kind; none requires SSA — the value-flow and path-sensitive kinds only want its reaching-def
encoding, which running after ssairgen supplies for free.

| Dimension | Stage computed | Soundness / Perf | Shape | In `.nmi`? | Status |
|---|---|---|---|---|---|
| Mutating-ness (self-ABI) | Sema | soundness | body scan + call-graph fixpoint | yes (ABI section) | built; call-graph fixpoint now via the shared SCC engine (168); fact-store write + `.nmi` serialization in 164 |
| Type shareability | Sema | soundness | structural (fields, recursive) | yes | built (M5) |
| Shareable requirement (param forwarded to a task sink) | inference | soundness | value-flow + fixpoint | yes | leaning; explicit `<shared T>` ships first |
| Function/closure-type shareability | Sema/inference | soundness | structural over captures | yes | deferred (132) |
| Conditional conformance (`Box<T>` shareable iff `T`) | Sema | soundness | structural | yes | built |
| Escape (→ stack/scalar promotion) | inference | perf | value-flow (intra) | interproc summary only | intra-fn built (166 graph + faithful/precise queries); precise-promotion consumption deferred (148) |
| Interprocedural escape summary | inference | perf | value-flow + fixpoint | yes (perf section) | Level-1 summary built (169, on 166 + 168); one module inference per module over the monomorphized lowering (202); public results published in the `.nmi` perf section and read by dependents as dependency results (164.4.3/164.6); promotion consumption deferred (164.5 → 148) |
| Fiber locality | inference | perf | value-flow + fixpoint | yes if interproc | future |
| Cross-fiber reachability | inference / runtime | perf (poss. soundness) | reachability + fixpoint | yes if a cross-module contract | future; GC scans all fibers today |
| Lives across suspension | inference | perf | liveness over the fiber CFG across `await`/yield points | yes if interproc (callee-may-suspend) | future; decides frame-held vs promoted placement across a yield |
| Inferred immutability | inference | perf (enables shareable) | value-flow (no write after construction) | yes | future; beyond the structural all-`let` rule type shareability uses |
| Transfer / handoff (single-owner move) | inference | perf | value-flow + reachability fixpoint | yes if interproc | future; the inferred form of the retired `send`/`consuming` annotation |
| Reference uniqueness / aliasing | inference | perf | liveness (form 1) + alias cardinality on points-to + a per-param retain/alias bit (form 2) | yes (retain/alias bit) | adopted as a perf fact (forms 1+2); form 1 first (liveness overlay), form 2 with the COW stdlib; form 3 (general may-alias) left to LLVM |
| Linear / use-exactly-once | Sema | soundness | path-sensitive CFG dataflow (storage) | type carries it | deferred (101/135) |
| Must-consume (deterministic cleanup) | Sema | soundness | path-sensitive CFG dataflow | consume obligation, if a contract | deferred (108) |
| Specialization bodies (`.bir`) | post-inference | perf | per-generic IR | yes (perf section, flag-gated) | future (100.5) |
| Fiber stack-depth bound | inference + call-graph | perf | call-graph fixpoint; local bound NOIR-computable | callee bound, if used | future (104); exact bytes need codegen |

Transforms, for contrast, are not inference and stay in stage 3: devirtualize, inline, stack promotion,
scalar promotion. Scalar promotion is the one genuine SSA consumer.

**Retired as source-level strategies / annotations.** The ARC-style bet — source-level reference counting
earned by isolation, region/uniqueness inference, the `send`/`consuming` and `weak`/`unowned` annotations
— is retired by the MMTk pivot (`memory-model.md`). Reference counting still runs *inside the collector*
(the LXR endgame is RC-primary + backup tracing), invisible to the language; the retirement is of RC as a
programmer-facing discipline. The compiler's own memory choice is placement (stack/frame promotion,
fiber-local allocation); the collector (the Nomu collector — generational Immix now, LXR later) owns the heap and
reclaims cycles automatically, so cycle potential reserves no slot. Two retired items re-enter above as
*inferred, optimization-enabling perf facts*, the move escape makes: **transfer/handoff** (the inferred
form of `send`/`consuming`, enabling fiber-local allocation + a sync-free move) and **reference
uniqueness/aliasing** (enabling in-place mutation and copy elision, `memory-model.md` §6.3).

---

## Substrate design

The value-flow family — escape, fiber-locality, cross-fiber reachability, transfer/handoff,
shareable-requirement — is one analysis, not several. Every decision below is settled.

### One graph, many reachability queries

Build a **points-to / reachability graph** once per function over the raw SSA, then answer each fact as a
reachability query on that fixed graph with a fact-specific set of terminal nodes (sinks).

- **Nodes** — abstract objects (allocation sites, plus a phantom object per incoming parameter) and the
  reference-typed SSA values / fields that point at them.
- **Edges** — points-to (value → object), field (object.field → object, from `fieldAddr`/`store`/`load`),
  value-flow (φ, calls).
- **Sink tags** on use sites — return, global-store, spawn-capture, channel-send, actor-store, and
  call-arg-to-callee-param-i.

Each fact is reachability to a terminal set:

| Fact | Terminal (sink) set |
|---|---|
| Escape (frame) | return ∪ global ∪ all cross-fiber sinks ∪ call-args the callee escapes |
| Cross-fiber reachable | spawn-capture ∪ send ∪ actor-store ∪ global-store |
| Fiber-local | complement of cross-fiber |
| Shareable-requirement | forward: a parameter reaches any cross-fiber sink |
| Transfer / handoff | reaches exactly one cross-fiber sink **and** source dead after (liveness overlay) |

The **cross-fiber sink taxonomy** (spawn captures, channel send, actor message args + field stores,
global stores) is the single definition that drives fiber-locality, cross-fiber reachability, transfer,
and shareable-requirement together. A reference embedded in a shareable value type handed across a
boundary counts, through the object's field edges.

### Flow sensitivity, per fact

Choose sensitivity per fact. A **flow-insensitive** points-to base is sound and cheap for the "ever
reaches a sink" facts (escape, fiber-locality, cross-fiber, shareable-requirement). A thin **liveness /
temporal overlay** serves only the facts that need ordering (transfer/handoff, lives-across-suspension,
point-wise uniqueness). The base graph is built once; the overlay rides the CFG only where a consuming
fact asks for it.

### Summary and composition

The summary abstracts the graph reachable from parameters, return, and globals — the Choi / Whaley-Rinard
shape. Baseline content (k-limited; see "Summary richness" below):

```
Summary(f):
  escape[param_i] : SinkKind     // strongest sink param_i (or its fields) reaches in f
  return          : provenance   // return aliases param_i | fresh alloc | escaped
  fieldEdges      : (node, field) → node   // param_i.field flows to param_j / return / fresh
```

At `y = f(a, b)`: instantiate the param nodes to the actuals, apply `escape`, wire `return` into y,
propagate `fieldEdges`. Compose bottom-up over the call graph; SCCs iterate to a fixpoint. This is the
object the `.nmi` perf section serializes as published results (one per definition; the erased body for
generics). The analysis runs over the whole body and reads two projections off the one graph: **local
facts** keyed to the function's own SSA values (consumed by this function's transforms — stack/scalar
promotion, in-place mutation) and the **escape result** (consumed by callers and, for the public surface,
published). Local facts are ephemeral; the escape result persists. The dataflow is the hub drawn in 164's
"What".

### Soundness direction

These are perf facts: start optimistic (NoEscape / fiber-local), widen toward the conservative state only
as evidence forces it, and at any cut (FFI, an unresolved dynamic call) assume the conservative sink.
Shareable-requirement is the one soundness fact; the explicit `<shared T>` bound ships first, so the
inferred form is a tightening that falls back to the annotation when unsure and never rejects on
uncertainty.

### Dynamic dispatch

At a witness call — `any I`, a cross-module erased generic in release, an indirect closure call — the
callee is unknown, so there is no single escape result. These are perf facts over an open world (separate
compilation lets a later module add a conformer), so the assumed result must be a sound upper bound over
all conformers, present and future. The result slot therefore lives on the **interface method (and
function type)**, read at the call site, with a pluggable fill:

- **Conservative** — worst case; always sound; the default for an open public interface.
- **Closed-world inferred join** — the bound is the join over a provably-closed conformer set; no
  annotation, no rejection; sound because the set is closed. **Free for visibility-closed interfaces** (a
  non-public interface cannot be conformed from outside its scope, so its conformer set is complete at
  that scope's compile). A `sealed`-style construct would extend this to a public-but-closed interface, a
  language-surface decision, deferred.
- **Declared contract** — the bound is declared on the interface and each conformer is checked at its own
  compile (can reject); sound even open-world; an annotation confined to an abstraction boundary. The
  alternative to `sealed` for the public case, also deferred.

The concrete path keeps full precision: the interface bound applies only on the dynamic path, and a
conformer called directly uses its own exact escape result. The "verify conformer ≤ bound" step is vacuous for
an inferred join (the join is an upper bound of its members by construction) and real only for a declared
contract.

### Scope-agnostic engine + the whole-program (LTO) avenue

At a final link the conformer world is closed, so the open-public precision problem dissolves — the same
closed-world join applies to everything. The engine is therefore built **scope-agnostic**: it takes a
call graph + a conformer set + a source of results and is indifferent to whether the scope is one module
(boundary open, conservative fills) or the whole build (boundary closed, precise joins). A per-module run
and a whole-program link-time run are the same engine under two drivers — the ThinLTO /
whole-program-devirtualization architecture.

Libraries are **distributed as source**, so the whole program's source is present at every build and the
world is always closable. There is no third-party-IR-distribution blocker, and the choice between open
(incremental) and closed (whole-program precise) is a build-mode decision. The `.nmi` is a
**build-internal** incremental-cache + interface artifact (published results now; bodies-as-IR can ride later for
a link tier to re-optimize), never a distribution format, so it evolves freely build to build while
staying byte-stable within a build for the incremental cache.

Sequencing: build the **per-module floor first** — precise static, free closed-world join where
visibility closes the set, conservative at open dynamic sites. Add the **whole-program link-time
closure** as a release tier when open-public dynamic dispatch measurably costs performance; it is then a
new driver over the existing engine plus an IR-carrying output, rather than new analysis. Keeping the
engine scope-agnostic and the format IR-extensible now holds the avenue open at no cost.

### Summary richness — k-limiting

The summary is **k-limited**: k bounds the depth of the parameter-reachable graph it keeps, interpolating
the precision span (k=0 escape bits only, k=1 the baseline relationships above, k=∞ the full reachable
sub-graph). **Level 1 is the floor.** The relationships it carries — return-aliases-param,
escapes-into-param — are what let a caller's escape/uniqueness analysis survive a call rather than
surrender at the boundary, by distinguishing a *recoverable* escape (into the return or another argument,
which the caller can still prove local) from a *terminal* one (global / cross-fiber). Below Level 1,
analysis is effectively intraprocedural.

k is both a precision dial and a **termination cap**: a recursive type produces unbounded object nesting,
so a finite k is what keeps the summary graph — and thus the interprocedural fixpoint's lattice — finite
and convergent. Some finite k is required regardless.

Cost. The per-function points-to graph build is **k-independent** (always full-fidelity for the body's
own transforms; O(function size), the bulk of the work). k scales only the summary layer on top — summary
size, per-call-site compose, and `.nmi` size — at worst O(P · b^k) in parameter count P and reference
fan-out b, but **bounded by the type's actual nesting depth**, so it saturates at small k for shallow
non-recursive types and adds nothing beyond. The real k-cost lands on deep / recursive / cyclic
structures, where each level unrolls one more layer at diminishing precision returns, and compounds at
the whole-program tier (b^k against the whole build's call graph).

Setting: hardcode per mode, not a prominent user knob. **Debug k=1**, **release k=2–3** (saturates most
non-recursive types for free), an escape-hatch flag for tuning/bisecting, and the highest k reserved for
the whole-program release tier where its cost is already budgeted. The schema stays k-extensible, so none
of these are format changes.

### Field sensitivity

The live choice is binary. "Fully field-sensitive" is unreachable — a field whose offset is hidden behind
a witness cannot be named — so any sensitive analysis is the hybrid, and the real options are
field-insensitive (collapse an object's fields to one node) against **field-sensitive as far as the IR
allows**. Resolved: the latter.

- **Sensitive on named struct/class fields**, keyed by `(object, field)` from `fieldAddr` (which already
  carries the static index; today's escape pass keys interior pointers on the base alone, so this is a
  key change, not new machinery). **Insensitive on array elements** (`elementAddr` indexes by a runtime
  value, so all elements collapse to one node) and on **opaque-witness `T`** (one node for the hidden
  layout).
- **Cost folds into k.** Field sensitivity *is* the fan-out b in the summary's O(P · b^k): sensitive sets
  b ≈ field count, insensitive sets b = 1. k already caps the resulting growth, so field sensitivity adds
  no new knob.
- **Sound for free in safe code** — no address arithmetic and static `fieldAddr` indices mean a field
  cannot be touched without naming it; the opaque fallback is the only conservative merge. The unsafe
  raw-memory surface (task 125) opts out separately.
- **Key fields by source name, not physical offset**, so layout reordering leaves the summary hash
  stable (adding/removing a field is an ABI change already).

Two deferred ways exceed this baseline, both additive: a witness contract that publishes per-field escape
for `T` (recovering sensitivity through an erased boundary per-module), and the whole-program tier (the
concrete type behind the witness is known at a closed link, so sensitivity returns with no extra
mechanism).

### Uniqueness / aliasing — forms 1 + 2

Uniqueness is a **perf fact** under the collector — it has nothing to do with safety or reclamation,
which the collector owns (`memory-model.md` §6.3). Its job is in-place mutation / copy elision for COW
value types (`Array`, `String`, `Dict`), move-instead-of-copy for a uniquely-held value dead after its
last use, and write-barrier elision for an unaliased object escape alone can't clear. It is the lever
that lets value semantics over heap-backed collections avoid copying on every mutation, which is where a
value-semantics language otherwise bleeds.

**Soundness asymmetry.** Concluding "unique" wrongly and mutating in place corrupts a value another holder
can see — a wrong-answer bug, not a dangling pointer. So the analysis **assumes aliased unless it proves
unique**, and takes the in-place path only on a proof (an elided check must be backed by a static proof;
where none exists, 276's header bits check at run time).

**Collector interaction.** Neither collector can say whether a buffer is shared right now: tracing keeps no
counts, and LXR's counts leave out stack references and are applied in batches. The run-time check is a shared bit
in the buffer header, set where a second holder is created, with a lent bit for arguments read from places other
code can reach; the collector clears the shared bit on buffers it reaches once
([276](../plans/tasks/276-copy-on-write-collections.md)). An exclusive bit guards an in-place mutation that runs
unseen code; inference elides it when that code cannot reach the mutated place. Static uniqueness elides the
marking and the check.

Two forms, both riding the substrate:

- **Form 1 — last-use / move.** When a value is passed or assigned and the source is dead after, the copy
  becomes a move. A liveness fact on the **liveness overlay already in the substrate**, so nearly free;
  overlaps transfer/handoff. **Built** for array-holding values (276.3): SSAIR generation emits `copyValue` where a
  value read from a holder gains a second one, and `MoveInference` (`ssairpasses`) makes it a move when the
  function owns the operand (built here, not a parameter or a load) and it is dead after
  (`computeSlotLiveness`). A move marks nothing.
- **Form 2 — buffer uniqueness for in-place mutation (the COW lever).** A value type's heap buffer is
  unique at a mutation point when it is unpublished (escape) **and** no second live reference was created
  (a duplication check on the points-to graph). Across calls it adds **one summary bit per parameter** —
  "does this function retain or alias param i" — carried in the `.nmi` (a bounded k-summary extension).
  Design now; build alongside the COW stdlib types that consume it.

**Form 3 — general may-alias / must-alias** is left to LLVM rather than rebuilt.

Dependency: Form 2's payoff lands when the COW collection types are built to consume the fact (mutate in
place when told unique, copy otherwise) — [276](../plans/tasks/276-copy-on-write-collections.md).
The inference is designable now; its value is realized when those consumers exist.

---

## Fact store

The fact store is the **hub**: the one in-memory structure every analysis writes its results into and
every consumer (this module's transforms, this module's interface emit) reads from. It decouples
producing a fact from consuming it — the escape *analysis* writes an escape result into the store; the promotion
*transform* and the `.nmi` emit each read it, independently.

- **Per-symbol, keyed by a stable symbol id.** The mangled name is the key — already stable across
  producer and consumer. **Per-definition, not per-instantiation**: a public generic has one result,
  computed over its erased/template body, so the store (and the `.nmi`) carries one record per definition.
- **Structured, not scalar flags.** A record holds typed facts — mutating-ness is a per-method bit,
  shareability a per-type bit, escape is per-parameter/return, stack-depth is per-function.
- **Sectioned with independent hashes.** Each record splits into an **ABI/soundness** section (facts a
  consumer must see to compile correctly — mutating-ness, shareability, conditional conformance) and a
  **perf** section (optimization facts — escape result, stack-depth, later uniqueness/fiber). Each
  section hashes independently and deterministically, so a body edit that changes perf facts but not the
  ABI leaves the ABI digest byte-identical — the property the incremental cache rests on (a debug
  dependent that consumed only the ABI stays cached). The hash is over a canonical encoding (sorted keys),
  stable across runs and insertion order.
- **Two writers, disjoint fields.** The cheap structural/scan facts (mutating-ness, type shareability)
  are written at the Sema altitude where they already run; the value-flow facts are written at the
  inference-stage altitude. They touch disjoint fields of a record, so writing is order-independent.
- **Extensible / versioned.** A new dimension is a field addition, not a format change; the record
  carries a schema version so the `.nmi` cache can reason across builds.
- **In-memory hub vs the `.nmi` file.** The store is the mutable in-flight state; the `.nmi` is assembled
  once from it (one file, sectioned, immutable, build-internal — see 164). Transforms and lowering read
  the store, never the file. A dependency's published results enter module inference as its dependency
  results; module inference runs once, over the module's one lowering (the monomorphized one, which holds
  each public generic's erased body), and the `.nmi` reads the published results from the store after it.

The store is plain infrastructure — a schema plus deterministic section hashing plus a two-writer API —
independent of the SCC engine that fills it and the analyses that produce the facts. It is built and
unit-tested on its own ([`plans/tasks/167-fact-store.md`](../plans/tasks/167-fact-store.md)); the engine
(168) and the escape summary (169) plug into it, and 164 wires the real writers and the emit.

## Analysis vs transform vs lowering

Keep the three roles distinct across the whole mid-end and backend:

- **Analysis** — produces results into the store. The escape *fact* lives here, separate from the
  promotion *transform* that consumes it.
- **Transform** — consumes facts, rewrites IR (stage 3). Promotion becomes a consumer of the escape fact
  rather than its producer.
- **Lowering** — `SSAIRToLLVM` + LLVM; consumes facts and IR, produces nothing that crosses a boundary.

---

## Placement

The substrate is **raw SSA** for value-flow inference, and **no current analysis relocates** — each stays
single-homed at the altitude where its inputs and its consumers already live. The 164 refactor adds
shared infrastructure: one fact store both altitudes write to, and one SCC fixpoint engine both altitudes
drive.

- **Soundness / error-producing checks run as early as they can — at Sema, on NOIR.** Writing a `let`
  field, reassigning `self`, a mutating call on an immutable receiver, a non-exhaustive `switch`: these
  surface before lowering, where AST spans are sharp and the user's var/let distinction is still present
  (SSA erases locals to values). Mutating-ness and its caller check therefore stay in Sema.
- **Structural type facts stay with the type system** — shareability + conditional conformance
  (`gen/Shareability.swift`), exhaustiveness (`passes/Exhaustiveness.swift`). They read declarations
  rather than bodies, so SSA offers them nothing.
- **Value-flow facts live on SSA** — the points-to graph (`ssairpasses/PointsToGraph.swift`) and its
  escape queries (`ssairpasses/EscapeQuery.swift`), the interprocedural escape summary
  (`ssairpasses/InterprocEscape.swift`), and later fiber-locality, cross-fiber reachability,
  shareable-requirement. These consume the materialized def-use the raw-SSA substrate supplies. (The
  legacy inline `EscapeAnalysis.swift` is the faithful oracle the graph reproduces.)
- **The SCC fixpoint is a stage-agnostic engine, not a stage** (`src/inference`, task 168). Driven at the
  Sema altitude for mutating-ness (over NOIR bodies + imported mutating-ness) and at module inference
  for the escape result (over the raw-SSA points-to graph). Each analysis plugs in at one
  altitude; the engine and the fact store (`src/facts`, task 167) are shared.

Current homes: mutating-ness `passes/Mutation.swift` (run from `Sema.check` over the shared SCC engine,
bundled with its soundness diagnostics and the caller mutable-receiver check); shareability + conditional
conformance `gen/Shareability.swift`; exhaustiveness `passes/Exhaustiveness.swift`; runtime-subset
`passes/RuntimeSubset.swift`; the points-to graph `ssairpasses/PointsToGraph.swift` with its escape queries
`ssairpasses/EscapeQuery.swift` (faithful + precise) and the interprocedural summary
`ssairpasses/InterprocEscape.swift`; the shared engine `src/inference` and the fact store `src/facts`. The
analysis/transform separation landed in [165](../plans/tasks/165-midend-pipeline-prefactor.md); wiring the
results into the store + emit + promotion is [164](../plans/tasks/164-formal-inference-stage.md). The
legacy `ssairpasses/EscapeAnalysis.swift` remains as `StackPromotion`'s default provider and the faithful
differential oracle.
