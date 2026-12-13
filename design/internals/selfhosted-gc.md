# Self-Hosted GC

**Status:** design draft (task 150). Bringing the garbage collector up in Nomu itself, one mechanism per
rung, each rung diffed against the matching MMTk plan as a correctness oracle while it was built.

**The Nomu collector is the only collector.** MMTk, its Rust binding and the C scheduler were retired
([197](../plans/tasks/197-retire-mmtk-and-c-scheduler.md)); every program runs on the Nomu scheduler and
collector. The rung logs below record the MMTk oracle each increment was diffed against when it was built;
the plan knobs they name (`NOMU_GC_PLAN`, `NOMU_SCHED`, `NOMU_RUNTIME`, `NOMU_GC_HEAP`, `NOMU_GC_MARKVERIFY`)
no longer exist. Correctness legs now run the Nomu collector itself: `NOMU_GC_STRESS` (a collection every N
allocated bytes), `NOMU_NURSERY_RESERVE`, `NOMU_MATURE_FLOOR`, and the driver threads (`tests/README.md`). This is the GC half of
self-hosting the runtime ([128](../plans/tasks/128-self-hosting-runtime.md)); the scheduler half stays
under 128, and [127 LXR](../plans/tasks/127-lxr-collector.md) is the final rung. Status tags:
**Decided**, **Leaning**, **Deferred**, **Open**.

**Scope of this draft.** The **ladder architecture + methodology**, the **shared substrate** that carries
across every rung, **rung 1 (NoGC)** in depth (§3), **rung 2 (mark-verify)** built with a per-increment
log (§9), **rung 3 (Immix)** in depth (§10), and **rung 4 (GenImmix)** in depth (§11) — the current build
target, landing on the self-hosted scheduler now that it is in place (`horizon.md`).

**Rung 1 progress — slice A built.** The bump-allocator **policy** is written in Nomu over the 125 raw
surface, under 149's subset rules: a `RawPtr` control block holds `{ base, cursor, limit }` (metadata in
the arena — no globals, no heap object), `bumpNew` carves an off-heap OS block, `bumpAlloc` bumps
fixed-size chunks and returns null on overflow. It compiles under `--runtime-subset=bumpNew,bumpAlloc`
with no violations (the first real client exercising the 125↔149 interlock), and is byte-identical under
NoGC and Immix-evacuation (`tests/fixtures/bump_alloc.nomu` + `tools/bump-alloc.sh`). **Slice B foundation built — the runtime prelude.** The allocator now lives in `src/stdlib/runtime/`,
a second embedded prelude compiled into every program (beside `core.nomu`) and **runtime-subset by
default** — the proper "designated file" for 149, replacing the interim `--runtime-subset` flag. Its
functions (`rtArenaNew` / `rtBumpAlloc`) are auto-subset-checked (a violation injected into the prelude is
flagged with no flag given) and callable from user code with no import (`tests/fixtures/rt_prelude.nomu` +
`tools/rt-prelude.sh`).

**Rung 1 complete — slice B built. The self-hosted allocator is a selectable plan.** Under
`NOMU_GC_PLAN=nomu` the codegen alloc seam (`__nomu_gc_alloc`, `LLVMGenRuntime.swift`) routes every managed
allocation at the Nomu bump allocator: the extern flag `__nomu_selfhosted_alloc` (a Rust `AtomicU8` set in
`nomu_gc_init`, mirroring `__nomu_barrier_active`) disables the MMTk-TLAB fast path and branches the slow
path to `__nomu_selfhost_alloc`, which lazily creates one arena (`rtArenaNew`) and bumps chunks
(`rtBumpAlloc`). The `addrspace(1)` object is produced at the seam via `ptrtoint`→`inttoptr` to `p1` — the
same integer→`p1` step the fast path uses, which `RewriteStatepointsForGC` accepts as a fresh GC base
(no `addrspacecast`, no `blessManaged` intrinsic, no FFI). MMTk is initialized NoGC and left idle as the
diff oracle. Type-id headers are stamped by codegen at the construction site (the existing contract),
so the allocator returns zeroed memory and never handles a `p1`. **Validated by the differential
(`tools/selfhost-gc.sh`):** class objects, closures, arrays, and a heavy allocation loop are byte-identical
under `NOMU_GC_PLAN=nogc` (MMTk) and `NOMU_GC_PLAN=nomu` (self-hosted); the full existing GC suite (through
GenImmix) is unaffected. **Known limits (first cut):** a single 256 MiB arena with no refill (overflow
returns null → a large-heap program would fault) and per-carrier state is process-global (single arena,
not per-carrier) — both are follow-ups before the heavier rungs. **Next: rung 2 (mark-verify).**

**Frame.** The collector is written in the 125 raw-memory primitives, under the 149 subset rules. It runs
hosted alongside the existing runtime first; the per-arch bootstrap floor (under 128) pairs with
self-hosting the scheduler, later. Ordering: `horizon.md`.

**Siblings:** the object model + address spaces the collector scans are `memory-model.md` §3 and
`c-types.md` §1–§3.2 (the type-id side tables, the variable-size array object); the allocation entry
point, statepoints, stack maps, and the inline alloc/barrier/poll hooks are `backend.md` ("GC backend
substrate"); the raw primitives the collector is built from are `unsafe-memory.md` (125); the subset
rules it is written under are `runtime-subset.md` (149); the per-carrier mutator + safepoint machinery is
`runtime.md` §6.

---

## 1. The ladder and its method

GenImmix is high on the complexity scale for a first collector — Immix regions/lines + marking +
evacuation, plus the generational nursery / write-barrier / remembered-set layer — so the collector comes
up one mechanism per rung, mirroring the NoGC→GenImmix ramp that worked for the MMTk integration, one
level down:

1. **NoGC** — bump allocator + all plumbing (the 125 raw surface, the bootstrap path, stack-map
   emission). Everything but collection. The heap only grows.
2. **Mark-verify** (diagnostic, no reclaim) — trace from roots, mark live, and emit an address-independent
   **fingerprint** of the marked set (§6); a separate MMTk run emits its own, and the two are diffed.
   Proves root scanning + tracing with zero reclamation or movement. A checkpoint; the heap still only
   grows.
3. **Immix** (non-generational) — the first real collector: line/block reclamation + evacuation (movement
   + pointer fixup) + region management. Diff against MMTk's non-generational Immix.
4. **GenImmix** — add the nursery, write barrier, remembered set. The one new variable is the
   generational layer, with self-hosted Immix as the reference. Diff against MMTk GenImmix.

Then [127 LXR](../plans/tasks/127-lxr-collector.md): swap reclamation to RC-primary; LXR uses Immix
backing, so rung 3's region machinery carries in.

**The method is the differential oracle — with clean collector separation.** Each rung runs the same
program two ways — under the new self-hosted plan and under the matching MMTk plan — and compares the two
runs. One variable enters per rung, with the previous rung (and MMTk) as the oracle, so a regression
bisects to the one mechanism just added. This is the harness `tools/arr-gc.sh` / `tools/gc-stress.sh`
already run (NoGC-vs-Immix differential); the self-hosted plan slots in as a third selector beside
`nogc` / `immix` (§6).

**One collector per process — never co-resident.** A run binds exactly one plan at init (one heap, one
allocator, one collector); MMTk and the self-hosted collector are both linked but mutually exclusive, so
two collectors never manage one heap. Comparison is always **across two separate runs**, including for
mark-verify: each side emits an address-independent fingerprint of its live set and the fingerprints are
diffed (§6), which keeps the collectors decoupled in every live process. The one case a fingerprint diff across runs cannot serve
is a **nondeterministic (concurrent) program**, whose two runs may legitimately reach different heap
states — so mark-verify runs on the deterministic single-threaded fixtures (as the GC fixtures already
are). Co-running as a passenger is held as a deferred fallback *only* for validating liveness under real
concurrency (§7); the ladder does not use it.

## 2. The shared substrate — reused unchanged across rungs

The GC integration (M6) built machinery that is collector-independent by design; the self-hosted rungs
reuse it rather than rebuild it. What carries across every rung:

- **Precise roots via LLVM statepoints.** `addrspace(1)` GC pointers + `RewriteStatepointsForGC` → stack
  maps read as precise roots (`backend.md`). Rung 1 keeps emitting these even though NoGC never reads
  them, so the plumbing is validated before rung 2 traces through it.
- **The single allocation entry point.** Every managed allocation goes through `__nomu_gc_alloc(size)
  -> ptr addrspace(1)` (`backend.md`, "single allocation" invariant), an inline entry with the
  per-carrier bump fast path inline and a slow-path call. This is the one point the ladder re-implements
  behind; the contract above it is fixed.
- **The explicit, scannable object model.** The 8-byte header carries a type-id (low 32 bits); codegen
  emits per-type-id side tables — the managed-pointer map (`nomu_gc_typemap`), fixed size
  (`nomu_gc_typesize`), and the variable-size kind + stride (`nomu_gc_typekind` / `nomu_gc_typestride`)
  (`c-types.md` §1, §3.2, `memory-model.md` §3). The self-hosted tracer (rung 2+) reads these same static
  tables from Nomu.
- **The inline barrier / poll hooks.** `__nomu_write_barrier` and the loop poll (`backend.md`) stay
  compiler-emitted; rungs fill their *policy*, not their placement.

So self-hosting moves the collector's **policy** (allocate, trace, reclaim, move) into Nomu while the
**codegen contract** (address spaces, statepoints, header, entry points) holds fixed. MMTk stays linked
as the differential oracle across the whole ladder.

## 3. Rung 1 — NoGC, in depth

**Goal.** Replace the allocator behind the single allocation entry point with a Nomu-written bump
allocator over OS memory, keep every other piece of plumbing intact, and never collect. The heap grows
monotonically; blocks are acquired from the OS and never returned. This proves the 125 surface, the 149
subset discipline, header stamping, per-carrier allocation state, and stack-map emission all work
end-to-end in Nomu, before any tracing lands.

### 3.1 Division of labor at the allocation entry point

**As built (slice B):** the self-hosted plan disables the inline fast path entirely and routes every
allocation through the seam's slow path to the Nomu allocator, producing `p1` via `ptrtoint`→`inttoptr`
at the seam. Keeping the inline fast path and having the Nomu allocator populate its cursor/limit (the
speed win described below) is a **perf follow-up** — correctness rung 1 takes the simpler slow-path-only
route. The rest of this section is the design intent for that follow-up.

The allocation path splits into a compiler-emitted part and a Nomu-written part:

- **Backend keeps (unchanged):** the inline fast path (load the current carrier's cursor/limit, bump,
  produce the result as `addrspace(1)`), statepoint insertion, stack-map emission, and the type-id side
  tables. The `addrspace(1)` production stays where it is already solved — a Nomu bump path cannot
  manufacture an `addrspace(1)` base without tripping `RewriteStatepointsForGC` (which rejects a GC base
  from a differing-addrspace cast, `memory-model.md` §3).
- **Nomu owns (new — subset code from 149, built on 125):** OS memory acquisition, carving raw blocks
  into bump regions, per-carrier state initialization, the **slow-path refill** (the call target the
  inline fast path branches to when the bump region is exhausted), and **header stamping** (writing the
  type-id into the 8-byte header of each fresh object).

The move re-points the slow path from MMTk's Rust into Nomu, and hands the inline fast path its
cursor/limit from Nomu-managed per-carrier state. The policy (where memory comes from, how blocks are
carved, when to refill) is Nomu; the `addrspace(1)`-producing arithmetic stays compiler-emitted. — the
**Leaning** division for rung 1; §7 records the held-back alternative (a raw-to-managed intrinsic exposed
to Nomu).

### 3.2 Memory source and layout

- **OS blocks via 125.** The allocator acquires large blocks through the 125 off-heap surface
  (`RawPtr.alloc(bytes:align:)`, an `mmap`-class entry). These are `addrspace(0)` raw memory the collector
  never scans as a heap object — they *are* the heap's backing store. NoGC never frees them.
- **Bump regions.** A block is carved into a linear bump region: a cursor and a limit. Allocation is
  cursor += size, check against limit, refill on exhaustion by carving the next block. This is the
  per-carrier TLAB shape MMTk provided, now in Nomu.
- **Header stamping.** Each object is `{ i64 header, payload… }`; the allocator writes the type-id (passed
  from the allocation site, or read from `nomu_gc_typesize` by the same id) into the header low 32 bits so
  the object is describable to the tracer at rung 2. Zero-initialization is preserved (fresh OS pages are
  zero; the bump region hands out zeroed memory).

### 3.3 Per-carrier allocation state

The allocator maintains **per-carrier** bump state (cursor, limit, current block), mirroring the
per-carrier MMTk `Mutator` (`runtime.md` §6) — one set per carrier thread (~4–16), bound at carrier init,
which bounds region count and protects the footprint thesis. Nomu code reaches the current carrier's
state through a blessed runtime intrinsic (on the 149 allowlist); the codegen contract that the fast-path
cursor/limit load is not hoisted or cached across a safepoint/suspend (`runtime.md` §6) holds unchanged.

### 3.4 Bootstrap

The allocator needs memory before the managed heap exists, so bootstrap runs entirely in the 125 raw
surface: at runtime init, acquire the first OS block via `RawPtr.alloc`; at carrier init, initialize that
carrier's bump state over a carved region. All bootstrap code is subset code (149) — it allocates nothing
through itself and takes no barrier or safepoint.

### 3.5 Subset compliance — rung 1 is 149's first real client

The allocator is the archetypal subset function: it must not allocate through itself (it uses `RawPtr`,
not `__nomu_gc_alloc`), emits no write barrier, and takes no compiler-inserted safepoint on the bump
path. 149's call-graph closure check validates exactly this, and the 125 primitives are the allowlisted
leaves that let it do real work (`runtime-subset.md` §5). The NoGC bump path leans on 149 lightly — it
avoids the forbidden emissions by construction, working over `addrspace(0)` memory — so the two can land
close together; the check is what keeps that discipline from silently regressing as later rungs add code.

### 3.6 What rung 1 excludes

No tracing, no marking, no reclamation, no movement, no barrier logic. The statepoint roots are emitted
but unread; the barrier and poll hooks stay in their inert/compiler-emitted form. The heap only grows.
Rung 1 is a checkpoint that isolates *allocation + all plumbing* from *collection*, so a bug here is an
allocation, header, or per-carrier-state bug, with nothing else in scope.

## 4. Rungs 2–4 — sketch

- **Rung 2 · Mark-verify.** The Nomu tracer reads statepoint roots (the plumbing rung 1 validated) and
  the type-id side tables (`nomu_gc_typemap`, kind/stride) to scan objects and mark the transitive live
  set, then emits an **address-independent fingerprint** of that set (§6). A separate MMTk run emits its
  own from its authoritative liveness; the two fingerprints are diffed across runs (clean separation, §1
  — no passenger tracer). Proves root scanning + object-model tracing in Nomu with no reclamation or
  movement. The object-model accessors (size, per-element pointer map) move into Nomu here, reading the
  same static tables the Rust binding reads today. The root-source mechanism — how the Nomu tracer
  reaches roots — is pinned in §9 (one `pcsp`-shaped frame-pointer-free stack walk, a single route across
  native targets); rung 2 comes up first on the existing C walk as scaffolding, then swaps in the Nomu walk.
- **Rung 3 · Immix (non-generational).** The first collector that reclaims and moves: line/block
  reclamation, evacuation (copy + pointer fixup), region management. With liveness trusted from rung 2, a
  bug localizes to reclaim / move / region. The region machinery is the large reusable piece — it carries
  into GenImmix and LXR. Diff against MMTk Immix. **In depth: §10** (mark-verify built, so rung 3 is the
  current rung).
- **Rung 4 · GenImmix.** Add the nursery, the write barrier (fill `__nomu_write_barrier` with Nomu
  logging logic — the header's logged bit is already co-designed for a one-GEP reach, `backend.md`), and
  the remembered set. Self-hosted Immix is the reference; the only new variable is the generational
  layer. Diff against MMTk GenImmix.

## 5. Relationship to 125 and 149

- **125 (unsafe raw memory).** The collector is written in `RawPtr` / `Ptr<T>`: OS blocks, header
  load/store, cursor arithmetic (`advanced(by:)`), and — at rung 2+ — reading object headers and side
  tables. Rung 1 is the first real consumer, so the 125 method surface (currently Leaning,
  `unsafe-memory.md` §4) gets pinned here against actual allocator use.
- **149 (runtime-subset).** The collector is written under the subset rules; rung 1 is 149's first client
  (§3.5). 125 §3.3 (interior-of-moving-heap raw pointers) first bites at rung 3, where evacuation holds
  raw pointers into the moving heap across relocation — the `noSafepoint` region (149) is the guarantee
  that makes that valid, closing 125's deferred gate.

## 6. Testing — the differential harness

Rung 1 extends the existing pattern (a `.nomu` example + a `tools/*.sh` asserting stdout, differentially
across GC plans; `tools/arr-gc.sh`, `tools/gc-stress.sh`):

- **Plan selector.** Add a self-hosted plan beside `nogc` / `immix` (a `NOMU_GC_PLAN=nomu`-style
  selector) that routes the allocation entry point at the Nomu allocator.
- **Rung 1 invariant.** Same program under `NOMU_GC_PLAN=nogc` (MMTk NoGC) and the self-hosted plan →
  **byte-identical output**, plus a monotonically growing heap with no corruption. This checks allocation,
  header stamping, and per-carrier state; there is no collection to diff yet.
- **Rung 2 — the live-set fingerprint.** Mark-verify compares liveness across two separate runs (clean
  separation, §1), so the comparison is over an **address-independent fingerprint** rather than raw object
  identity: at a forced GC point each side, from its own authoritative live set, emits (a) per-type live
  object counts / live bytes (MMTk already computes live bytes via `count_live_bytes_in_gc`) and (b) a
  canonical-order content hash over each live object's `(type-id, scalar field bytes)`, walking from roots
  in a deterministic order. Matching fingerprints prove the self-hosted tracer marked exactly the
  reachable set — catching both a missed live object and a wrongly-marked dead one (dead objects sit on
  the NoGC-growth heap, so a false mark shows up in the hash). Fixtures are deterministic single-threaded
  programs so the two runs reach the same heap state.
- **Rung 3+.** Immix / GenImmix reuse the arr-gc / gc-stress byte-identical-under-evacuation checks, now
  with the self-hosted plan as the collecting leg.
- **Unit level.** The allocator's block carve, refill, and header stamp are testable in isolation over a
  `RawPtr` block, independent of the collector.

## 7. Held back / deferred

- **Raw-to-managed intrinsic exposed to Nomu.** An alternative to §3.1: expose a blessed
  `blessManaged(RawPtr, typeid) -> T` producing an `addrspace(1)` value at the allocation site, so the
  bump fast path itself moves into Nomu. More of the allocator in Nomu, but it puts the delicate
  statepoint-base production in front of hand-written code. Rung 1 keeps that production compiler-emitted;
  revisit if a later rung needs the fast path in Nomu. — **Deferred.**
- **Returning OS memory.** NoGC never frees blocks; whether the mature collector returns empty blocks to
  the OS (madvise/decommit) is a rung 3+ footprint question, now task
  [225](../plans/tasks/225-return-memory-to-the-os.md). — **Open.**
- **MMTk retirement.** Retired by [197](../plans/tasks/197-retire-mmtk-and-c-scheduler.md), without a
  GenImmix-vs-MMTk benchmark: retirement was decided regardless of its result, so it would only have
  measured distance. Performance is benchmarked against Go and Swift once the language is complete. The
  last commit with MMTk stays in history. — **Decided.**
- **Passenger co-running for concurrent liveness.** Moot with MMTk retired: there is no second collector
  to co-run. Liveness under concurrent programs is checked by collecting legs and output checksums.

## 8. Open questions

- **Per-carrier state access** — the exact intrinsic shape Nomu uses to reach the current carrier's bump
  state (149 allowlist), and how it composes with the no-hoist-across-safepoint contract.
- **`addrspace(1)` production** — **Resolved.** The Nomu allocator returns a `RawPtr`; the seam produces
  the managed object with `ptrtoint`→`inttoptr` to `p1` (the fast path's existing integer→`p1` step), which
  `RewriteStatepointsForGC` treats as a fresh GC base — no `addrspacecast`, no `blessManaged` intrinsic
  (§7), no FFI. The production stays compiler-emitted at the seam; the allocator never handles a `p1`.
- **Side-table reachability** — confirming the codegen-emitted static tables (`nomu_gc_typemap`, …) are
  addressable from Nomu at rung 2 (static symbols reached as `RawPtr`), and whether the accessor is a
  language intrinsic or plain raw reads.
- **Root-source mechanism** — **Resolved (§9).** GC root scanning is a frame-pointer-free `pcsp`-shaped
  stack walk over a PC-keyed root map, one route across the native targets; rung 2 brings the tracer up on
  the existing C walk first, then swaps in the Nomu walk under the fingerprint-diff guard. wasm uses a
  shadow stack (deferred, §9).
- **Hosted vs. bootstrap split** — the ladder runs hosted alongside the existing runtime; which pieces
  need the per-arch bootstrap floor (128) and when, versus staying hosted through rung 4.

## 9. Root scanning — the walk mechanism (rung 2 root source)

**Decided.** GC root scanning is a **stack walk**: from each safepoint it reconstructs the live Nomu
frames and reads their pointer slots. It runs at every collection, on the pause path, so the walk is the
performance-sensitive case — separate from exception unwinding and debugger backtraces, which are rare and
tolerate a slow, full-featured mechanism. The walk mechanism is pinned below.

**Two things the walk needs per frame:** (a) the frame boundary + return address, to step to the caller;
(b) which slots hold live pointers — the roots. Part (b) is the precise stackmap, inherent to precise GC
and already emitted: the GC frame table, one record per function with each stop's root slots
(`src/llvmpasses/GCFrameTable.cpp`, read by `runtime/stackwalk.nomu`). Part (a) is where the mechanism choice
lives.

**Three candidate mechanisms for (a):**
- **CFI / DWARF interpreter** (what libunwind does). General — any frame, any PC, full register recovery —
  and the standard tables external debuggers/profilers consume. A per-frame bytecode interpreter (slow)
  and a runtime library dependency; ill-suited to the GC's frequent walk.
- **Frame-pointer chain.** Two loads per frame via a reserved FP register. Fast to walk, and carries an
  always-on cost on ordinary execution (the reserved register + prologue save/restore — ~1–2% on x86-64
  where registers are scarce), and is wrong at arbitrary PCs (mid-prologue / async).
- **Per-PC frame-size table (Go `pcsp` shape).** Read the frame size from a PC-keyed table, step by it.
  Fast to walk, reserves no register, correct at arbitrary PCs. The frame-size data it needs is already in
  the frame table (each function record's stack size).

**Pin — one `pcsp`-shaped route for all native targets.** The root map is PC-keyed, with SP-relative slot
offsets and a per-function frame size. The GC walk is frame-pointer-free: read the current SP/PC, look up
the record, read the roots, add the frame size, repeat — stopping at the first return address with no
record (the Nomu→C boundary; roots live only in Nomu frames because safepoints are inserted only in Nomu
code). A single compiler/runtime path across arm64, x86-64, and RISC-V. Rationale by target:
- **x86-64:** frame-pointer-free reclaims a general register — the axis the performance thesis cares about
  — while keeping the fast walk.
- **macOS/arm64:** the ABI mandates the frame pointer regardless, so `pcsp` reclaims nothing and costs
  nothing there. Measured on the GC fixtures, the whole stackmap is 0.02–0.13% of the binary, and `pcsp`
  adds no data beyond it (frame sizes already present) and no extra per-frame lookup (the record is looked
  up for slots anyway). The mandated frame pointer stays available as a free assist for debugger backtraces.
- **`.eh_frame` / compact-unwind stays emitted on every target.** External debuggers (lldb/gdb) and
  profilers read it, and it is the fallback for stepping through foreign frames under an FFI build.
  Emitting it costs binary size only, nothing at runtime.

**Frame pointers are a per-target knob, not a mechanism requirement.** Mandated where the ABI requires
(arm64), dropped where it costs a register (x86-64). The `pcsp` route works either way.

**Dependency — fixed-size frames.** A per-PC frame size assumes the frame size at a PC is a compile-time
constant. A frame doing dynamic stack allocation (`alloca` / variable-length stack storage) has no
constant size and would need a frame pointer for that frame. Nomu's stack strategy (104) keeps frames
fixed-size, which keeps the `pcsp` walk total; revisit if dynamic stack storage is ever added.

**Trajectory.** The PC-keyed table is the first of a `pcsp`/`funcdata` family. When a sampling profiler or
async preemption arrives (arbitrary-PC stops), extend the same table with per-PC register-recovery columns
rather than adopting a general DWARF interpreter — Go runs its profiler and `defer`-on-panic off exactly
such tables while keeping consumption fast. The rung-2 root map is shaped (keyed by return address, per
PC) so those columns add without a reformat.

**wasm — a separate root scheme. Deferred.** WebAssembly exposes no addressable native call stack, so
neither a frame-pointer chain nor a `pcsp` walk applies. Precise roots on wasm come from an explicit
shadow stack (or WasmGC / host GC). The root-source interface is shaped so a shadow-stack implementation
replaces the stack walk without disturbing the tracer. — **Deferred.**

**lldb is decoupled from this choice.** External debuggers unwind with their own machinery over the
`.eh_frame` / DWARF the backend emits, not the runtime walker, so they keep the full feature set (register
recovery, inline frames, variable inspection) regardless of the GC's `pcsp` walk. Keeping frame pointers
where the ABI has them and continuing to emit standard unwind + debug info is what keeps lldb working;
preserving debug locations through `RewriteStatepointsForGC` keeps its source view accurate (a test
obligation). The built-in per-fiber backtrace rides the same `pcsp` walk for the frame list + line numbers;
register/variable inspection is left to lldb over the emitted DWARF.

**A second root source — the typed-root shadow stack (erased generics, task 100.4.3.6).** An erased `T`
value lives in an opaque byte buffer the precise stackmap cannot see into (its interior managed pointers
are not `addrspace(1)` SSA roots and SROA cannot split the buffer), so the `pcsp` walk alone misses them.
Generated code therefore registers each live non-POD `T` buffer on a **per-fiber shadow stack** — a list
of `{prev, buffer, vwt}` nodes allocated in the registering frame (fixed-size entry allocas, so the
`pcsp` fixed-frame dependency holds), with the list head in the fiber control block (offset 288). At STW,
`nomuSchedWalkRoots` walks each stopped fiber's list (`rtWalkShadow`) after its `pcsp` frames: for each
node it reads the VWT's `type_id` (the value-layout GC descriptor offset, backend.md §4 / task 100.4.7.4),
and emits `buffer + off` for every managed offset in that descriptor's pointer map — slot addresses that
then ride the ordinary evacuation + in-place fixup (§10.6–10.7) exactly like stackmap roots. POD `T` is
left unregistered (its descriptor has no managed offsets anyway). **Built:** consumer-side registration for
non-POD unbounded erased arguments (`emitErasedExternalCall` brackets the call with
`rtShadowSave`/`rtShadowPush`/`rtShadowPopTo`). **Deferred:** producer-internal composed buffers
(`erased.box`/`erased.enum`) — see 100-modules.md §100.4.3.6 for the lifetime / loop-alloca / nested-field
hazards.

**Rung 2 sequencing — building the tracer before the walk (revised).** Rather than borrow the C stack
walk as throwaway scaffolding, rung 2 builds the tracer, marking, and fingerprint first in Nomu **seeded
from an explicit root**, on single-root-reachable fixtures diffed against MMTk. This removes root discovery
as a variable while the tracer is validated, keeps every new line in Nomu (no runtime.c growth), and lands
the reusable collector code first. Root discovery then follows as its own step — the `pcsp` root map +
frame-pointer-free Nomu walk — swapping the seed for real stack roots under the fingerprint-diff guard.

**150.2 (mark-verify) progress — 150.2.1–150.2.8 built. Single-thread root scanning + the cross-run
fingerprint diff are complete and oracle-checked.** ("Increment N" below = subtask 150.2.N.)
- **150.2.1 · side-table reachability (built).** The Nomu tracer reads the codegen-emitted per-type-id
  side tables (size, kind, stride, managed-pointer map; `c-types.md` §1/§3.2) through six `Runtime.gcType*`
  accessors that lower to the existing runtime accessors — **no new runtime C**. Differentially validated:
  a Nomu-side table dump is byte-identical to the C `NOMU_GC_TYPEMAPS` dump in one process
  (`examples/mark_types.nomu` + `tools/mark-types.sh`).
- **150.2.2 · seed-based mark (built).** `rtMarkVerify` (runtime prelude, subset code) traces the
  transitive live set from a seed root and marks each object with a header mark bit (bit 32 of the header —
  the type-id occupies the low 32 bits, high bits zero, so marking leaves the type-id recoverable). No
  reclaim, no move. `addrOf(obj)` (a `ptrtoint` on the managed `p1`, codegen-only) supplies the seed.
  Validated on a graph exercising reachability, a shared child counted once (the mark bit), and a dead
  heap object excluded (`tests/fixtures/mark_verify.nomu` + `tools/mark-verify.sh`).
- **150.2.3 · address-independent fingerprint (built).** Each live object contributes its type-id and
  its scalar (non-pointer) field words to a summed, order-independent fingerprint; every managed slot and
  the header are skipped, so no address enters it. Because it excludes addresses, it is byte-identical
  across the two GC plans (MMTk and the self-hosted allocator use different address ranges) — the sharp
  test that no pointer leaked in, and the precondition for the cross-run diff. Word-granularity for now
  (8-byte-aligned fields; sub-word scalars are a later refinement).
- **150.2.4 · array coverage (built).** `tests/fixtures/mark_verify_arr.nomu` seeds from an `Array<Box>`
  handle, exercising the tracer's variable-size (`kind==1`) path in both the mark loop and the content hash:
  the handle's `bufptr` is followed into the buffer, each element slot scanned via the per-element pointer
  map, and every live Box marked. `TOTAL 5` (handle + buffer + 3 Boxes) tests buffer scanning; the
  fingerprint stays address-independent across plans (element pointers excluded, scalar words folded).
- **150.2.5 · stack-map access + parse (built).** Toward real roots: the `__llvm_stackmaps` (v3)
  section is reached from Nomu **libc-free** via the linker section-bracket symbols
  (`section$start$…`/`section$end$…`, `\01`-prefixed to skip Mach-O `_` mangling), exposed as
  `Runtime.gcStackmapBase` / `gcStackmapSize` — no `getsectiondata`, no new runtime C. The v3 structure is
  parsed in Nomu (`rtStackmapEnd` + `rtU16`/`rtU32`/`rtAlign8` in the prelude), self-validated: the version
  byte is 3 and stepping every variable-length record lands the cursor exactly on the section size
  (`examples/stackmap_probe.nomu` + `tools/stackmap-probe.sh`). The existing stackmap already carries the
  `pcsp` data — per-function `StackSize` in its function records, SP/FP-relative slots in its statepoint
  records — so no new codegen root map is needed for the first cut.
- **150.2.6 · the pcsp walk + real-root integration (built).** `rtCollectRoots` (runtime prelude)
  recovers the live roots from the current stack, self-hosted and libc-free: anchor on the caller frame
  (its SP is `llvm.frameaddress` + 16, its PC is `llvm.returnaddress`), look the PC up in the parsed
  stackmap, read each `kind==3` root slot (`SP + offset`, or `SP + StackSize − 16 + offset` for the
  FP-relative slots), then step to the caller by `SP += StackSize` — no frame-pointer chain, no libunwind.
  Two anchor intrinsics (`Runtime.gcFrameAddr`/`gcReturnAddr` → `llvm.frameaddress`/`returnaddress`) and a
  `noinline` mark on `rtCollectRoots` (so the frame intrinsics resolve to its own frame) are the only new
  codegen; no runtime C. End-to-end (`tests/fixtures/walk_mark.nomu` + `tools/walk-mark.sh`): the walk recovers
  the handle of a live `Array<Box>`, hands it to the tracer, which marks the live set (handle + buffer + 2
  Boxes = 4) and emits a fingerprint **identical across both GC plans** — a stale/garbage root would fault
  or diverge, so the match proves the recovered root is real and the whole self-hosted chain (walk →
  tracer → fingerprint) is sound.
  - *Notes / limits:* the walk reads `kind==3` (stack-spilled) slots; `RewriteStatepointsForGC` spills GC
    roots to the stack, so `kind==1` (register) is not needed in practice (a later refinement if it
    appears). A root must be genuinely live at the walk's statepoint — an optimizer that drops a
    dead-after value legitimately records no root there (a fixture-design point, not a walk limit). arm64
    frame layout assumed (FP/LR pair at CFA-16); the per-arch constants generalize with the target.
  - *Constraint — the walk loop must stay in the frameaddress function (found the hard way).* The walk
    reads its caller's roots at the caller's call statepoint, and the caller only spills those roots there
    because the walk function reads memory through a pointer derived from `llvm.frameaddress` — that memory
    effect, appearing in the same function the caller calls, is what makes the optimizer keep the caller's
    live GC values spilled at the statepoint. Factoring the loop into an ordinary helper (anchor computed in
    `rtCollectRoots`, loop in a callee reading through an argument pointer) moves that effect out of the
    caller's direct callee: the caller stops spilling and its roots vanish from the statepoint (nloc drops
    to the 3 meta locations, zero roots recovered). `alwaysinline` on the helper did not fold it back
    reliably in the current pipeline. So `rtCollectRoots` keeps the frame-reading loop inline. This makes
    the current-stack walk sensitive to codegen changes; a parked-fiber or STW walk (which anchors on a
    *saved* context, where roots were already spilled at the park/safepoint) does not depend on this
    caller-spill effect, so it can factor the loop freely — the coupling is specific to reading the walk's
    own live caller.
- **150.2.7 · multi-frame walk, differential vs the C walk (built).** `tests/fixtures/walk_multiframe.nomu`
  holds roots in two frames (inner: 33, 44; outer: 11, 22) and runs `rtCollectRoots` immediately before
  `sleep(0)`; under `NOMU_GC_SMOKE` the C libunwind walk runs at that same safepoint. The Nomu pcsp walk
  recovers `{33,44}` from inner and `{11,22}` from outer — stepping `inner → outer → main` and terminating
  cleanly at the C boundary — and its distinct root set matches the C walk exactly (`tools/walk-multiframe.sh`).
  This validates the frame-stepping (`SP += StackSize`, return address at `[CFA-8]`) against the proven
  oracle. Compiled with `NOMU_NO_ESCAPE=1` so the leaf `Box` roots are heap-allocated (else stack-promoted,
  the same requirement `gc-smoke` has). Single-thread root scanning is now complete and oracle-checked.
- **150.2.8 · the MMTk-side fingerprint, cross-run diff (built).** MMTk now emits the **same** summed,
  address-independent fingerprint over **its** authoritative live set that the Nomu tracer emits over the
  roots it walks — the independent oracle. `mv_obj_hash` in the Rust binding (`gcbinding/lib.rs`) ports
  `rtObjHash` term-for-term (wrapping i64, prime 1099511628211, header + managed slots skipped);
  `scan_object` (once per live object during the trace) folds it into a global sum under
  `NOMU_GC_MARKVERIFY`, reset at GC start (`stop_all_mutators`) and printed as `MMTK-FP <sum>` at GC end
  (`resume_mutators`). A Nomu fixture drives one deterministic collection through a new `RawPtr.gcForceCollect()`
  intrinsic (Sema + SSAIRToLLVM → C `rt_gc_force_collect` → Rust `nomu_gc_force_collect(mutator)` →
  `handle_user_collection_request`, using the C thread-local `rt_mutator`). Under **immix** + `NOMU_GC_MARKVERIFY`
  the fixture forces a GC (→ B), then runs the self-hosted pcsp walk + tracer over the same real stack roots
  (→ A), and asserts A == B in one run (`examples/mark_verify_oracle.nomu` + `tools/mark-verify-oracle.sh`,
  live set = Array<Box> handle + buffer + 3 Boxes = 5). Apples-to-apples now that both trace real roots: a
  missed live object or a wrongly-marked dead one moves one sum and not the other. The tracer runs *after*
  the GC, so it reads objects at their post-collection locations — fine, the fingerprint excludes addresses;
  MMTk's mark bits are side metadata, so the Nomu header bit 32 never collides.
- **Handed to [128](../plans/tasks/128-self-hosting-runtime.md) — full-runtime root-scanning integration
  (128.3).** The **parked-fiber + scheduler-root sources** (`scan_parked_fibers`, `rt_sched_head`; task
  **128.3.1**) are now built and oracle-checked there: the parked-fiber pcsp walk over a saved context, and
  the scheduler root read self-hosted via `RawPtr.gcSchedHead()` (a direct load of the C global, diffed in
  one process against a C read; `examples/sched_root.nomu`). With those, root scanning is self-hosted for all
  three source shapes buildable now — live stack, saved/parked context, and global. The one remaining piece,
  **STW-over-all-mutators integration** (invoking the self-hosted walk at a real STW safepoint over all live
  mutators; task **128.3.2**), reuses the proven saved-context walk (`rtWalkFrom`) but couples to the
  scheduler/carrier machinery (each running carrier's saved safepoint context, carrier enumeration), which is
  the scheduler half under 128 (needs 128.1).
  The collector-policy ladder proves marking/tracing/fingerprint hosted on the existing C scheduler; wiring
  the self-hosted walk into a real STW lands with the scheduler, so this slice moves to 128, and rung 3
  proceeds while it waits. The single-frame walk here uses the C libunwind walk as its in-process oracle (the
  cross-run fingerprint diff cannot serve, since a concurrent program's two runs may reach different heaps).
- **Next on the collector-policy ladder:** rung 3 (Immix) — reclaim + move (line/block reclamation,
  evacuation + pointer fixup, region management), driven off the existing C STW handshake while hosted.

## 10. Rung 3 — Immix, in depth

**Ladder placement (Decided).** Immix is where the self-hosted collector first reclaims and moves, so it
is a real functioning GC and the ladder's pause point: after it the work turns to the scheduler half
(128.1), then GenImmix (150.4) lands on the self-hosted scheduler, then MMTk retires (`horizon.md`, the
150 card). Rung 3 runs **hosted on the existing C runtime** — the C STW handshake and, where the
self-hosted STW-over-all-mutators walk is still absent (128.3.2, blocked on the scheduler), the proven
root walk over stopped/deterministic contexts. It reuses the rung-2 tracer (`rtMarkVerify`) for liveness,
so a rung-3 bug localizes to one of three added mechanisms: reclaim, move, or region management. The
oracle is MMTk's non-generational Immix, through the existing byte-identical-under-evacuation harness
(`arr-gc` / `gc-stress`) with the self-hosted plan as the collecting leg.

**What rung 3 adds over mark-verify.** Mark-verify traced, marked, and fingerprinted on a monotonically
growing heap. Rung 3 turns the heap into reclaimable, defragmenting regions and adds three mechanisms:
region-structured allocation (§10.2–10.3), line/block reclamation (§10.5), and evacuation with pointer
fixup (§10.6–10.7). The object model, the tracer's slot-walk, the pcsp root walk, and the header mark bit
carry in unchanged.

### 10.1 Match MMTk's Immix geometry (Decided)

The self-hosted Immix uses the same region constants as MMTk's Immix so the differential is
apples-to-apples and a divergence points at policy, keeping geometry out of the variable set:
- **Block** — 32 KiB, the unit acquired from and returned to the block pool.
- **Line** — 256 bytes, the unit of reclamation inside a block (128 lines per block).
- **Large-object threshold** — read from the same `__nomu_max_non_los` the codegen fast path already
  publishes (`gcbinding/lib.rs`): objects above it go to a separate non-moving large-object space (LOS),
  since the copy allocator cannot evacuate an object larger than the line/block bound. The self-hosted LOS
  is a coarse page-granular free list at first (§10.3).

Blocks come from the 125 off-heap surface (`RawPtr.alloc`), the same source rung 1 uses for its arena;
Immix carves them into lines rather than one linear bump region.

### 10.2 Region metadata (Decided: side tables in Nomu)

Immix needs per-line and per-block state: line mark marks (live/free), block state (free / recyclable /
unavailable), and per-block free-line bookkeeping. Two placements were considered:
- **In-band block headers** — reserve the first line(s) of each block for its metadata. Keeps metadata
  next to the data (cache-local on sweep) and costs a slice of every block.
- **Side tables keyed by block/line index** — a separate metadata region indexed by `(addr − heapBase) /
  lineSize`, mirroring MMTk's side-metadata layout.

**Decided: side tables**, because it matches MMTk's structure (easing the diff), keeps object layout
identical to rung 1/2 (the tracer and fingerprint stay untouched), and generalizes to the mark/forwarding
side metadata GenImmix and LXR add. The line mark table is one byte per 256-byte line (0.4% overhead);
the block table is one entry per 32 KiB. Both are allocated once over 125 raw memory at heap init, sized
to the reserved address range.

### 10.3 Allocation into recyclable space

The bump path becomes a **hole-aware bump**: allocate linearly inside a run of contiguous free lines (a
hole), and when the hole is exhausted find the next hole in the current recyclable block, or acquire a
fresh block from the pool. This is the standard Immix allocator shape:
- **Small objects (≤ line)** — the normal allocator: bump within the current hole, advance to the next
  hole / block on overflow.
- **Medium objects (> line, ≤ threshold)** — an **overflow allocator** that goes straight to fresh
  (fully empty) blocks, so a large object never has to fit in the small gaps of a recyclable block.
- **Large objects (> `__nomu_max_non_los`)** — the LOS: allocate whole pages, never moved, marked in
  place, reclaimed as whole allocations.

The per-carrier state rung 1 established (cursor/limit) generalizes to per-carrier `(cursor, limit,
currentBlock, currentHole)`; the no-hoist-across-safepoint contract on the cursor/limit load
(`runtime.md` §6) is unchanged. First cut may run single-carrier (as rung 1 did) and generalize with the
scheduler work.

### 10.4 Marking and line marking

Object marking already exists — the rung-2 tracer sets header bit 32 and walks slots through the type-id
tables (`rtMarkVerify`). Rung 3 adds **line marking**: as each live object is marked, mark the line(s) it
occupies in the line mark table. The object's exact bounds are known (start address + size from the
type-id tables), so lines are marked precisely; Immix's conservative "mark one extra line" convention (to
cover an object that abuts the next line) is available as a fallback if a precise-bounds edge case
appears. A block with no marked lines after tracing is wholly dead; a block with some marked and some free
lines is **recyclable**; a block with all lines marked is **unavailable** this cycle.

### 10.5 Reclamation (sweep)

After tracing, sweep the line mark table per block:
- **Free lines** (unmarked) rejoin their block's holes for the next allocation cycle.
- **Free blocks** (no marked line) return to the block pool for reuse; returning empty blocks to the OS
  (madvise/decommit) is a footprint follow-up (§7, Open).
- **Recyclable blocks** (mixed) are queued for the hole-aware allocator to fill next cycle.
Reclamation is the mechanism that distinguishes a leak (a marked-live line never freed) from an
early-free (a reachable object's line swept), and those fail distinguishably against the oracle: a leak
grows the heap past MMTk's, an early-free corrupts a live object the fingerprint/output then catches.

### 10.6 Evacuation (defragmentation)

Immix copies to defragment when fragmentation warrants it. The self-hosted scheme mirrors MMTk's
forward-during-trace:
1. **Select source blocks.** Before tracing, choose fragmented blocks (few live lines, many holes) as
   evacuation candidates, budgeted against available free blocks (evacuate only what fresh blocks can
   absorb — the `__nomu_max_non_los`/copy-reserve bound the binding already respects).
2. **Copy on first visit.** When the tracer reaches a live object in a candidate block that is not yet
   copied, allocate a fresh slot (the copy allocator, into non-candidate blocks), `memcpy` the object,
   and install a **forwarding record** in the original (§10.8).
3. **Fix up pointers.** The referring slot the tracer came through is rewritten to the new address; every
   later reference to the same object reads the forwarding record and is rewritten too. Because the
   self-hosted tracer already walks every managed slot (`rtMarkVerify`), the evacuating variant writes the
   forwarded address back into each slot as it visits it — one store added to the existing slot walk.

Non-candidate blocks are marked in place exactly as §10.4–10.5; only objects in candidate blocks move.
This is the "opportunistic evacuation" that makes Immix a mostly-non-moving collector with defragmentation
when needed.

### 10.7 Pointer fixup — one store on the existing slot walk

The tracer's slot walk (fixed-object managed-offset map; array-buffer per-element map) is the exact place
fixup happens: for each managed slot, read the child, follow its forwarding record if forwarded, mark the
target, and store the (possibly updated) pointer back. Roots are fixed the same way — the pcsp walk
(`rtWalkFrom` / `rtCollectRoots`) already yields the address of each root slot, so a forwarded root's slot
is rewritten in place. This keeps fixup as a small delta on machinery rung 2 built, rather than a new pass.

### 10.8 Forwarding record — where it lives (Decided: pointer in payload word 0, state in header high bits)

Evacuation needs, per object, a forwarding state (not-forwarded / being-forwarded / forwarded) and, once
forwarded, the new address. The header's low 32 bits hold the type-id and bit 32 holds the mark; the
remaining high bits are free but too few for a full pointer. Options:
- **Forwarding pointer in the original's first payload word, 2 state bits in the header high bits.** The
  object is copied before the original is clobbered, so overwriting payload word 0 of the *stale* copy is
  safe; the tracer reads the state bits, and if forwarded, reads word 0 for the target. Matches the
  classic Immix/MMTk forwarding-word approach.
- **Forwarding pointer in a side table** keyed by object address. Keeps the object bytes untouched
  (simpler to reason about) at the cost of a second side structure and a lookup per reference.

**Decided: pointer-in-payload-word-0 + 2 header state bits** — it needs no new side structure, the state
bits sit in already-free header space, and it matches the oracle's layout. Single-threaded first cut needs
no atomics on the state bits; the being-forwarded state and a CAS are added when the collector runs
concurrently; the parallel minor adds them (§11.7). The one guard is a build-time check that no managed type is smaller than
one payload word (150.3.6 verifies this against the type tables; header + ≥1 field holds for every managed
type today).

### 10.9 STW and the collection driver (Decided: hosted on the C handshake)

Rung 3 does not bring up its own stop-the-world. It runs the collection body between the existing C
`nomu_gc_stop_the_world` and `resume_the_world` (`gcbinding/lib.rs`, `runtime.c`), the handshake M6 built
and `gc-smoke-stw` validates. The self-hosted collection is: stop → collect roots (the pcsp walk over each
stopped context; single-thread/deterministic fixtures first, since STW-over-all-mutators self-hosted
scanning is 128.3.2, blocked on 128.1) → trace + mark + line-mark + evacuate → sweep → resume. When the
self-hosted scheduler lands, the same collection body drives off the self-hosted STW with no change to the
collector logic — the driver swaps, the policy holds.

### 10.10 Relationship to 125 and 149 — the moving-heap gate opens here

Rung 3 is where 125 §3.3 (interior raw pointers into a moving heap) first bites: evacuation holds raw
pointers into the from-space and to-space across the copy, and the sweep holds raw line/block pointers
across reclamation. The guarantee that makes this valid is the **`noSafepoint` region** (149): the
collection body runs with no safepoint, so no other party moves the heap under these raw pointers. Rung 3
closes 125's deferred moving-heap gate by being its first real client, the way rung 1 was 149's first
client. The collector stays subset code: it allocates through 125 (block pool, side tables), never through
`__nomu_gc_alloc`, and takes no compiler-inserted safepoint on the collection path.

### 10.11 Testing — the differential, now with a collecting leg

- **Byte-identical under evacuation.** `arr-gc` / `gc-stress` run under `NOMU_GC_PLAN=nomu` (self-hosted
  Immix) and MMTk Immix; output must match byte-for-byte, and the heap must shrink after collection rather
  than grow monotonically (the rung-1/2 invariant inverts here — reclamation is now expected).
- **A fragmentation fixture.** A program that allocates, drops interleaved objects to fragment blocks,
  then forces a collection (`RawPtr.gcForceCollect()`, built at 150.2.8) — asserting live objects survive
  at new addresses (evacuation happened), dead lines/blocks were reclaimed (heap shrank), and output
  matches the MMTk Immix leg.
- **Fingerprint still holds.** The rung-2 address-independent fingerprint (§6) is invariant under
  evacuation by construction (it excludes addresses), so it stays a live check that evacuation moved
  bytes faithfully and fixed up every pointer — a missed fixup dangles and diverges the fingerprint or
  faults.
- **Unit level.** Line marking, hole finding, block state transitions, and the forwarding record are each
  testable in isolation over a `RawPtr` block, independent of a full collection.

### 10.12 What rung 3 excludes

No nursery, no write barrier, no remembered set — the generational layer is rung 4 (GenImmix), which lands
after the scheduler self-host. The `__nomu_write_barrier` hook stays inert through rung 3 (Immix is
non-generational, `c-types.md`). Returning empty blocks to the OS is a footprint follow-up (§7). Concurrent
/ parallel collection (multiple GC workers, atomic forwarding) is out of scope; the first cut collects on
one worker under STW, and the concurrency comes with the scheduler.

### 10.13 First-cut scope (Decided) and remaining tuning

**First-cut scope, locked:** single-carrier allocator + collection (generalize per-carrier with the
scheduler, 128.1); force-evacuate all candidate blocks for a deterministic diff before tuning a
fragmentation trigger; collection driven by `RawPtr.gcForceCollect()` on single-thread/deterministic
fixtures (STW-over-all-mutators is 128.3.2, blocked on the scheduler); forwarding record as §10.8. These
match the rung-1/rung-2 discipline (single-arena first, deterministic force-collect) and keep every
increment diffable against MMTk Immix.

Remaining tuning, deferred inside rung 3 (each with the MMTk Immix oracle):
- **Copy reserve / evacuation budget** — **Built (150.3.8).** Source count is capped at available empty
  blocks (free list + never-used) minus a 1/16 reserve; each source needs at most one to-space block, so the
  reserve is always free at collection end. Budget 0 (near-full heap) makes the collection non-moving.
- **Defragmentation trigger** — **Built (150.3.8).** A block is an evacuation source iff the last sweep
  found it sparsely live (`0 < count ≤ 64` of 128 lines), read from the per-block `defragTable` histogram.
  The threshold value and a spill-based block-selection order (in place of the current forward scan) are the
  remaining policy knobs, and ride on the same histogram.
- **LOS reclamation granularity** — page-granular free list first; coalescing only if large-object churn
  in the fixtures demands it.

### 10.14 Increment ladder (150.3.1–150.3.8)

Rung 3 comes up in eight increments, each one mechanism with an oracle, mirroring the rung-2 ladder
(150.2.1–150.2.8). Canonical list + status in the 150 card's **## Subtasks**; the shape:
1. **150.3.1 — region substrate. Built.** Block pool over 125 + side metadata tables (line marks, block
   state), unit-tested (carve, index math, state transitions); no allocation change yet. Prelude
   `rtImmixNew` / `rtBlockAddr` / `rtBlockIndexOf` / `rtLineIndexOf` / `rtBlockState` / `rtSetBlockState` /
   `rtLineMarked` / `rtMarkLine` / `rtClearLine` / `rtAcquireBlock`; byte-per-entry line/block tables over
   zero-filled 125 memory; one new intrinsic `RawPtr.toInt()` (ptrtoint) for addr→index math.
   `tests/fixtures/immix_region.nomu` + `tools/immix-region.sh`.
2. **150.3.2 — region-structured allocator. Built.** `rtImmixAlloc`: 8-align, bump within the current
   32 KiB block, refill a fresh block from the pool on overflow; routed behind the codegen
   self-hosted-alloc seam under `NOMU_GC_PLAN=nomu` (`nomuSelfhostAlloc`, 8192-block / 256 MiB space).
   Non-collecting, heap grows. Byte-identical to MMTk NoGC across `selfhost-gc` (classes/closures/arrays/
   heavy) and a 3-block-crossing fixture (`tests/fixtures/immix_alloc.nomu` + `tools/immix-alloc.sh`). Hole
   reuse *within* swept blocks (line-granular hole scan) is not needed until recyclable blocks exist, so it
   lands with reclamation (150.3.5); objects larger than a block need the LOS (150.3.3).
3. **150.3.3 — large-object space (LOS). Built.** `rtLosAlloc`: an object larger than a block is allocated
   whole off-heap with an 8-byte link word ahead of it, linked off the space's `losHead` for later
   reclamation, never moved; `rtImmixAlloc` routes `need > 32768` there. First-cut LOS threshold is the
   block size (32 KiB) — objects that cannot fit a block; aligning it with MMTk's `__nomu_max_non_los` (so
   near-block objects also skip blocks) is an evacuation-efficiency tuning item (150.3.7), and the
   medium-object *overflow allocator* (routing >line objects to fresh blocks to avoid small holes) only
   matters once swept recyclable blocks exist, so it folds into 150.3.5. Validated by a large `Array<Int>`
   whose buffer grows past a block into the LOS (`tests/fixtures/immix_los.nomu` + `tools/immix-los.sh`),
   byte-identical to MMTk NoGC.
4. **150.3.4 — line marking (diagnostic). Built.** `rtMarkVerifyImmix` traces as rung 2 and additionally
   marks each live *in-heap* object's lines (`rtMarkObjLines`; LOS objects header-marked only). A new
   intrinsic `Runtime.gcSelfhostSpace()` reaches the space the objects live in. `rtLineMarkCheck`
   independently re-derives the line set (unmark-walk) and confirms completeness (every live object on
   marked lines) + soundness (marked-line count == live footprint), returning 0. No reclaim — a checkpoint
   like mark-verify; object marking + fingerprint are the rung-2 logic (checked cross-plan by `mark-verify`).
   `tests/fixtures/immix_line_mark.nomu` + `tools/immix-line-mark.sh` (Array<Box>, 52 live, LINECHECK 0).
5. **150.3.5 — sweep reclamation (non-moving). Built — the first functioning self-hosted collector.**
   `rtImmixCollect` = clear line marks → mark live (header + line marks) → reclaim by block
   (`rtImmixSweepBlocks`: dead block → free list, mixed → recyclable, full → unavailable) → reclaim the LOS
   by whole chunk (`rtImmixSweepLos`) → unmark → reset the allocator. The allocator became hole-aware
   (`rtNextHole` scans free-line runs; `rtNextAllocBlock` draws reclaimed-free → recyclable → never-used),
   so reclaimed + recyclable space is reused and the heap does not grow when garbage was collected.
   Validated by `tests/fixtures/immix_sweep.nomu` + `tools/immix-sweep.sh`: two equal garbage batches bracket a
   collection; blocks are reclaimed, the heap does not grow across the second batch, the live set survives
   (non-moving). Driven explicitly on a deterministic single-thread root set (as mark-verify drove the
   tracer); driving it automatically at a real STW so whole programs (`arr-gc`/`gc-stress`) collect
   end-to-end under `NOMU_GC_PLAN=nomu` is the driver-coupled integration (128.3.2, blocked on the
   scheduler, §10.9). The medium-object overflow allocator (§10.3) folds in here as a later refinement; the
   first cut skips holes too small for the request.
6. **150.3.6 — forwarding word + copy primitive. Built.** Header bit 33 = forwarded, new address in payload
   word 0 (§10.8). `rtCopyObject` (size read → fresh slot → `rtCopyWords` → `rtSetForwarded`),
   `rtIsForwarded` / `rtForwardingPointer`, `rtObjSize`. `rtCheckPayloadWord` confirmed **0** types lack a
   payload word (the §10.8 assumption holds for every managed type). Unit-tested in isolation (copy, forward,
   read back): `tests/fixtures/immix_forward.nomu` + `tools/immix-forward.sh`.
7. **150.3.7 — evacuation + pointer fixup. Built — the moving collector.** `rtImmixEvacCollect` snapshots
   `freeCursor` as a from-space boundary (force-all: every block handed out before the collection is a
   candidate), points the copy allocator past all candidates (free list emptied, recyclable scan set to the
   boundary) so copies land only in fresh to-space, then forward-during-traces (`rtImmixEvacMark` +
   `rtEvacuate`): each candidate is copied on first visit (installing the §10.8 forwarding record), each
   managed slot and the root are rewritten to the survivor's address as the trace visits them, and every
   survivor is line-marked at its final location. The 150.3.5 sweep then reclaims the emptied from-space.
   Returns the root's new address — the root moves under force-all, so the caller adopts it (the pcsp-root
   rewrite is 128.3.2). Shared children and cycles resolve through the forwarded-bit guard in `rtEvacuate`
   and the mark-bit guard, so each object is copied and scanned once; LOS objects are out of heap range, so
   they are scanned for fixup but never moved. `noSafepoint` (149, held by every the `runtime` package (`src/stdlib/runtime/`) function)
   is what makes holding raw pointers into the moving heap across the copy sound — this closes 125 §3.3's
   deferred moving-heap gate as its first real client. `rtImmixCollect` (non-moving, 150.3.5) stays as the
   separate path; unifying the two behind a defrag trigger is 150.3.8. `tests/fixtures/immix_evac.nomu` +
   `tools/immix-evac.sh` (root moved, a live Box moved and its value reads back through the fixed-up slot,
   the address-independent fingerprint is invariant across the move — a missed fixup diverges it — and
   from-space was reclaimed).
8. **150.3.8 — copy reserve + defrag trigger. Built — rung 3 complete as a hosted collector.**
   `rtImmixCollectDefrag` is the general collector: `rtSelectDefragSources` reads `defragTable` (each block's
   live-line count recorded by the last sweep — MMTk's "previous GC mark histogram drives this GC's defrag")
   and marks a block DEFRAG_SOURCE (block-state 3) iff it holds live data but is sparsely filled
   (`0 < count ≤ rtDefragThreshold()`, 64 of 128 lines), capping the source count at the **copy reserve
   budget** = available empty blocks (free list + never-used) − reserve (1/16, floor 1). Since each source
   needs at most one to-space block, selecting ≤ budget sources leaves the reserve free even if a source
   turned out full — evacuation never runs out of to-space; when the heap is near-full (budget 0) no sources
   are chosen and the collection is non-moving. `rtEvacuate` now keys off block-state 3, so the same trace
   body (`rtImmixEvacMark`) serves all three collectors: zero sources = non-moving (`rtImmixCollect`), all
   used blocks sources = force-all (`rtImmixEvacCollect`, which sets state 3 on every used block), and the
   fragmentation-selected middle = `rtImmixCollectDefrag`. `defragTable` is a per-block side table added to
   the space descriptor (now 120 bytes, `defragTable@112`); the sweep records the histogram for the next
   collection. The first collection has no histogram (table zeroed), so it never evacuates and only seeds it
   — evacuation is thereby demonstrably conditional. `tests/fixtures/immix_defrag.nomu` + `tools/immix-defrag.sh`
   (sparse survivors fragment the heap; the first collection is non-moving, the second selects the fragmented
   blocks and compacts their survivors to new addresses, the fingerprint is invariant, and the sources are
   reclaimed). Remaining defrag-policy tuning (the threshold value and a spill-based block-selection order in
   place of the simple scan) rides on this histogram as a front-end change.

Rung 3 is now complete as a hosted collector — region substrate, allocator, LOS, line marking, sweep,
forwarding, evacuation, and the copy-reserve/defrag trigger. The multi-mutator STW that drives it in a real
concurrent program is 128.3.2, after the scheduler (128.1); per the horizon sequencing the ladder pauses
here and the work turns to the scheduler self-host (128.1) before GenImmix (150.4).

## 11. Rung 4 — GenImmix, in depth

Rung 4 adds the generational layer on top of the rung-3 whole-program moving collector: a copying nursery,
a live write barrier, a remembered set, and a minor-collection driver. Self-hosted Immix (§10) is the
reference; the one new variable is the generational machinery. The oracle is **MMTk GenImmix**
(`NOMU_GC_PLAN=genimmix`, already the default MMTk plan — `gcbinding/lib.rs`), through the same
byte-identical / fingerprint-invariant harness the earlier rungs use.

Everything in §10 carries in unchanged: the block pool and side tables (§10.2), the per-carrier TLAB
allocator (150.3.10), the `rtEvacuate` copy + slot-fixup body (§10.6–10.7), the forwarding record (§10.8),
and the STW + slot-emitting root walk (150.3.9). A minor collection is an `rtEvacuate` over a restricted
from-space (the nursery) with an extra root source (the remembered set); a major collection is the existing
§10.8 defrag collector.

### 11.1 Nursery — a bounded copying young space (Decided)

The nursery is a **copying** young generation, matching MMTk GenImmix (the alternative, StickyImmix's
in-place mark-bit young generation, would diff against MMTk StickyImmix instead — off this ladder — so it is
rejected). Young objects bump-allocate into the nursery; every minor GC evacuates **all** nursery survivors
into the mature Immix space (promote-all, Appel-style — the whole nursery is one generation) and recycles
the nursery blocks.

- **Placement:** nursery blocks are carved from the existing shared block pool and tagged with a new
  `NURSERY` block state in the block-state table (§10.2), so no second heap or mmap region is added. Mature
  blocks are the pool's non-nursery blocks. This reuses the pool, the per-carrier TLAB, and the line tables.
- **Size:** **bounded** — a quarter of the heap's limit, clamped to 4–64 MiB, on top of the limit mature
  space grows to (heap sizing, `plans/tasks/230-heap-sizing.md`), giving a predictable minor-GC pause. The
  flexible/Appel "nursery = all free blocks" sizing is a later throughput knob, not the first cut.
- **Allocation:** the per-carrier TLAB (150.3.10) bumps into a nursery block; refill draws a fresh nursery
  block from the pool under the space lock and, when the nursery reserve is exhausted, triggers a minor GC
  rather than a mature refill. Refill takes clean blocks only, never a recyclable mature block's holes:
  nothing marks the lines a fill uses, so after the next minor resets the scan the same holes are handed out
  again over live objects; and an object placed there reads as logged, so the barrier would miss its nursery
  pointers. The minor's promotions fill those holes instead: its copy allocator takes recyclable blocks
  before clean ones, keeps its place from one minor to the next (a major resets it), and marks each promoted
  object's lines, so each hole is used once per major cycle and live objects in recyclable blocks always lie
  on marked lines. Promoted objects are unlogged, so the barrier sees their stores.

### 11.2 Write barrier — reuse the inline fast path, self-host the slow path (Decided)

The barrier is **object-remembering** (log the mutated object, rescan its slots at minor GC), matching
MMTk's GenImmix `ObjectBarrier`. The inline fast path is already emitted (`__nomu_write_barrier`,
`LLVMGenRuntime.swift`): post-store, gate on `__nomu_barrier_active`, region-shift the object address, test
its log bit, and call the slow path only on the first mutation of an object since the last GC. Rung 4
reuses that encoding unchanged and supplies the self-hosted side:

- Map a **self-hosted log-bit side table** and point `__nomu_logbit_base` / `__nomu_logbit_log_region` at
  it (the inline fast path reads exactly these globals; MMTk owns them under the MMTk plans, the self-hosted
  init path owns them under `NOMU_GC_PLAN=nomu`).
- Set `__nomu_barrier_active` from the self-hosted init path (it stays 0 under rung-3 Immix, which is
  non-generational).
- Route the slow path to a **Nomu** remembering routine (in place of MMTk's `rt_gc_write_barrier`) that
  sets the object's log bit and appends the object to the remembered set.

Only an old→young store needs remembering, but the barrier logs any first mutation of a logged object; the
minor GC filters at scan time (a remembered object with no nursery referent contributes nothing). This
matches MMTk and keeps the fast path a pure log-bit test.

**As built: the log bit is header bit 36** (262.5.5; it replaced the side table above). The fast path
(`__nomu_remember`) loads the object's header and tests the bit: one load, against the side table's four
dependent loads (the range block's address, the heap's start and length, the table, then the log byte) and its
range check. Only objects in the heap are ever unlogged, so the range check went: large, immortal and stack
objects keep the bit clear. Every allocation writes a whole header, so a new object starts logged; a minor
sets the bit in a promoted copy's header before publishing it, the major's trace on every survivor, and the
slow path (`rtGcRemember`) clears it with a compare-and-swap, so exactly one carrier remembers the object.
A dead object keeps its bit until its memory is reused, so a major clears nothing. Richards, which never
collects and so measures the check alone: 573 → 510 ms, against 496 ms under `gc_immix` (no barrier). LXR's
barrier logs fields, in side metadata; it is designed with LXR ([127](../plans/tasks/127-lxr-collector.md)).

### 11.3 Remembered set — per-carrier mod-buffers (Decided)

Each carrier owns a **mod-buffer** appended to (lock-free) by its barrier slow path, mirroring the
per-carrier TLAB architecture (150.3.10) and keeping the barrier off the space lock. At the minor-GC STW
the coordinator drains every registered carrier's mod-buffer and scans each logged object's managed slots
as additional roots (alongside the stack roots the §10 walk already emits), forwarding any nursery referent
and rewriting the slot in place. Buffers reset at end-of-collection with the log bits.

### 11.4 Collection driver — minor and major (Decided)

- **Minor GC** fires when the nursery reserve is exhausted. At the STW it evacuates the nursery
  (from-space = the `NURSERY` blocks) into mature Immix via `rtEvacuate`, using stack roots + the drained
  remembered set as the root set, promotes all survivors, then resets the nursery blocks and the log bits.
  The mature space is not swept.
- **Major GC** is the existing §10.8 defrag collector, fired on mature pressure or when a minor GC cannot
  place its promotions (mature headroom exhausted). It collects the whole heap (nursery + mature) as rung 3
  does today. The trigger site (`rtImmixRefill`, at a nursery-full event) chooses the kind: it compares the
  free mature blocks against a floor — the worst-case promotion (the whole nursery) plus a margin, raised by
  `NOMU_MATURE_FLOOR` — and escalates to the major below the floor, else runs the minor. One check covers both
  failed promotion and mature pressure, because both show as too few free mature blocks; the defrag major is
  heap-pressure-safe, so it runs even when the minor could not.
- **Post-major generational state.** After a major every survivor is mature and the nursery is empty, so the
  log-bit invariant is re-established: the whole log-bit table is wiped to logged (freed regions hold future
  young objects, which must never trip the barrier) and every live survivor is set unlogged in the final
  unmark walk (so the next minor's barrier catches its cross-generation stores). A stale unlogged bit on a
  freed region would falsely remember a young object — the minor treats a remembered object as mature and
  non-moving, so a young object in the remembered set corrupts the collection; a missing unlog on a survivor
  would silently drop a mature→young pointer in the next minor.

### 11.5 Increment ladder (150.4.1–150.4.5)

Rung 4 comes up one mechanism at a time, each diffed against MMTk GenImmix, mirroring the earlier rungs:

1. **150.4.1 — nursery substrate.** `NURSERY` block state, per-carrier young TLAB, bounded-reserve
   accounting; young allocations land in the nursery, non-collecting. Byte-identical to MMTk (no GC yet).
2. **150.4.2 — self-hosted log-bit table + barrier activation. Built.** The log-bit table is a side table on
   the space descriptor (`logbitTable@144`), one unlogged bit per 8-byte region (log_region = 3, matching
   MMTk's granularity so the inline fast path reads it verbatim). The alloc seam arms the barrier globals at
   space creation (`__nomu_barrier_active`, `__nomu_logbit_base`/`log_region`), plus a heap-range guard
   (`__nomu_logbit_heap_lo/hi`) the shared fast path uses to skip off-heap (LOS / immortal) objects the
   self-hosted table does not cover — full range [0,MAX) under MMTk (global side metadata), the Immix range
   under self-host. The C seam routes the slow path to `rtGcRemember` under `__nomu_selfhosted_alloc`: it
   re-tests the log bit (the actor path bypasses the inline test), clears it, and appends the object to the
   carrier's mod-buffer (`rt_self_modbuf_get`, reset at end-of-collection by `rt_modbuf_reset_all`). The table
   starts all-logged, so young objects never trip the barrier; only promotion (150.4.3) sets the unlogged bit,
   so the remembered set stays empty non-collecting and the suite is unchanged. `tests/fixtures/gen_barrier.nomu`
   verifies it: an `rtSetUnlogged` hook simulates promotion, an old→young store remembers the object once, a
   second store to it elides the slow path. Still non-collecting (the buffer just fills).
3. **150.4.3 — minor collection. Built.** `rtImmixCollectMinor` turns the NURSERY blocks into evacuation
   sources and promotes every survivor into fresh mature Immix (reusing `rtEvacuate` + the forwarding record):
   the roots are the stopped mutator's stack slots plus the drained per-carrier remembered set
   (`Runtime.gcDrainModBufs` → `rt_modbuf_drain`), and the trace is Cheney over promoted objects only — the
   mature space is never scanned, so a mature→young pointer survives solely via the remembered set. Promoted +
   remembered objects are re-marked unlogged; the emptied nursery blocks are reclaimed whole (mature is not
   swept). Fires when the nursery reaches its reserve (`rtImmixRefill` → `rtSelfhostMinorGc` parks the mutator;
   the STW coordinator reads a collection-kind flag at sched+176 and runs `nomuSchedStwCollectMinor` rather
   than the defrag major), opt-in via `NOMU_NURSERY_RESERVE` (0 = disabled) so the default path stays major-
   only until the minor collector is robust across all object types + multi-carrier (150.4.5).
   `tests/fixtures/gen_minor.nomu` drives ~48 real minor GCs; a Holder promoted to mature then pointed at a fresh
   nursery Box survives via the remembered set, checksum-identical to MMTk GenImmix. *Deferred:* mature-garbage
   reclaim + minor/major escalation → 150.4.4; multi-carrier remset + full suite under the minor collector →
   150.4.5.
4. **150.4.4 — minor/major interplay + trigger policy. Built.** At a nursery-full trigger `rtImmixRefill`
   escalates to a full defrag major (`rtSelfhostOom`, kind 0) instead of a minor (`rtSelfhostMinorGc`, kind 1)
   when free mature blocks fall below a floor (worst-case promotion + margin, raised by `NOMU_MATURE_FLOOR`);
   the major reclaims mature garbage and collects the nursery, covering both failed promotion and mature
   pressure. Under the generational trigger the major (`rtImmixCollectRootsDefragGen`) re-establishes the
   log-bit invariant post-collection — wipe the table to logged (`rtClearLogTable`), set every survivor
   unlogged in the final unmark walk (`rtGenUnmarkAndUnlog`); the pre-150.4.4 path (no reserve) runs the plain
   defrag unchanged. `tests/fixtures/gen_major.nomu` drives ~128 minors interleaved with ~18 majors; a
   cross-generation pointer created *after* a major survives the next minor, checksum-identical to MMTk
   GenImmix (77 / 4242 / 94950). *Deferred:* multi-carrier remset + full suite under the minor collector →
   150.4.5.
5. **150.4.5 — multi-carrier remset correctness.** The full suite (gc-concurrent / gc-oom / gc-actor /
   gc-string / gc-anybox) under self-hosted GenImmix at 1/2/4/8 carriers, checksum-identical to MMTk.

Rung 4 matched its oracle and MMTk was retired ([197](../plans/tasks/197-retire-mmtk-and-c-scheduler.md));
next is [127 LXR](../plans/tasks/127-lxr-collector.md) on rung 3's region machinery.

### 11.6 What rung 4 reuses vs adds

- **Reused:** block pool + side tables (§10.2), per-carrier TLAB (150.3.10), `rtEvacuate` + forwarding
  record (§10.6–10.8), the STW + slot-emitting root walk (150.3.9), the OOM-driven collection coordinator
  (150.3.11), and the inline barrier fast path (`backend.md`).
- **Added:** the `NURSERY` block state + nursery reserve accounting, the self-hosted log-bit table + barrier
  slow path, the per-carrier mod-buffers, and the minor-collection driver (a restricted-from-space
  `rtEvacuate` with the remembered set as an extra root source).

### 11.7 Parallel minor (Decided)

The minor's trace and copy run on several threads inside the pause. Objects, the barrier, the remembered
set and the mutator's view are unchanged. Priorities, in order: soundness, pause length, then total CPU.
Task: [262](../plans/tasks/262-collector-gaps.md) 262.5.7.

**Workers: the coordinator and the parked carriers.** A carrier that acks a stop waits in
`rtSchedStwParkCarrier` for the stw-gen bump. Before each wait it calls `rtMinorHelp`, which joins an open
minor. The coordinator recruits them (`rtMinorRecruit`): it opens the job (`rtMinorJob`) and wakes stw-gen's
futex without bumping it, once for each helper the team allows, so that many parked carriers look at the job.
**The team is sized by the work:** one helper for every 64 blocks (2 MiB) the last minor's copies took, at
least one, as HotSpot sizes its GC threads by heap size. The workers count the blocks as they take them, under
the copy lock, so sizing costs nothing per object. Past what a minor's work spreads over, more helpers spin,
contend and sleep: on binary-trees and the enum tree at 8 carriers, waking every carrier cost up to 1.8× the
CPU of the sized team for the same wall time and pauses (262.5.7.6). Growing the team on demand (a busy worker
wakes another while none is idle) grew it to every carrier on these minors and did no better. The team does grow
by the same measure (`rtMinorGrow`): every `NOMU_GC_PARALLEL_MIN` objects after its recruit, the coordinator
sizes the team by the blocks this minor's copies have taken so far, and wakes the difference. A large minor after
a run of small ones (binary-trees builds a tree after near-empty minors) otherwise ran on one helper: its p99
minor 9.0 → 5.5 ms, longest 14.1 → 12.0 ms (262.5.3.5). The coordinator starts work at once; a helper that arrives late joins the
trace in progress. A carrier woken between its look at the job and its wait sleeps through that minor, which
costs a helper and nothing else. `NOMU_GC_THREADS` caps the workers (the carriers and the coordinator by
default). A carrier whose fiber
is in C acks through its claim (`rtClaimInC`) and keeps running C code, so it does not help. A join count
records the helpers inside the trace, and the coordinator waits for it to reach zero before the reclaim, so
no helper touches collector state after the trace ends. Go takes the same route (its GC workers run on its
Ps); a dedicated worker pool (HotSpot, MMTk) was the alternative, at the cost of a thread lifecycle and
sizing of its own.

**Forwarding: claim, then copy.** §10.8 reserved a being-forwarded state for this. It is header bit 33 with
collector mark value 3, a value the mark never takes (it rotates 1 ↔ 2, and new objects hold 0). A worker
reaching an unforwarded nursery object:

1. reads the header h and CASes it to the busy state; a failed CAS means another worker claimed it;
2. on success, allocates from its own copy cursor, copies the object, writes h with this cycle's mark into
   the copy's header, marks the copy's lines and sets its log bit (unlogged), writes the copy's address into
   the original's payload word 0, then stores the forwarded header (bit 33, mark value 0) with an atomic
   store, so a reader that sees it also sees word 0 and the copy;
3. on failure, spins on an atomic load of the header until it reads forwarded, then reads word 0.

The winner alone pushes the copy for scanning, so the copy's mark needs no CAS. Only nursery objects are
claimed, and only workers touch them while the world is stopped. Majors, the verifier and the serial path
never see the busy state. Copy-then-CAS (HotSpot's) was the alternative; it needs the whole forwarding
record in one word, the header, which would change §10.8 for majors as well.

**Work: a local stack per worker and a shared chunk pool.** The trace is depth-first: a worker pops an
object and forwards its slots, pushing each copy it wins. Workers first claim the roots in ranges of 64 by
an atomic counter (stack slots, then the remembered set); one worker claims the large-object list whole. A
depth-first stack over a tree stays shallow (tens of entries), so sharing is driven by demand: every 32
objects a worker checks for idle workers and an empty pool, and if both, moves the bottom half of its stack
(at most a chunk of 256), the entries nearest the roots, into the pool, and wakes the idle. A lock guards the
pool, and the lock orders a chunk's entries (and the copies they name) for the worker that takes it.
Termination: a worker with an empty stack raises the idle count and waits for a chunk, spinning briefly and
then sleeping on the pool's chunk count. A worker leaves idle only by taking a chunk under the lock, and only
a working worker adds one, so "every joined worker idle and the pool empty", seen under the lock, holds from
then on; the worker that sees it marks the job done with a CAS on the joined count, which also closes it to
late joins. The coordinator then waits for every helper to leave before reclaiming the nursery.
Binary-trees' roots are its recursion's frames, one subtree each, the largest about half the nursery's
survivors, so the pool is what spreads the work. Chase-Lev deques with stealing balance more finely and can replace the pool
later without touching the rest.

**Copy allocation: a cursor per worker.** Each worker has a record (`rtCopyWorker`): its copy cursor and its
work stack. It bumps within its own block and takes whole blocks (recyclable, then free) from the shared
allocator under `rtCopyLock`. A worker keeps its block from one minor to the
next, as the serial cursor keeps its place, and a major resets every cursor. The minor's room check (whether
the reservation's free blocks could hold the whole nursery, `rtGenCollect`) adds one block for each worker's
part-filled block.

**Races and why each is absent.**
- *A slot.* Each slot is forwarded by one worker: stack slots are distinct, the remembered set holds each
  object once a cycle (`rtGcRemember` clears its log bit with a compare-and-swap), each copy is scanned by the worker
  that won it, and each large object enters once.
- *Line marks.* A byte per line, and a worker marks only lines in its own blocks.
- *Log bits for promoted objects.* The bit is in the copy's header, which the copier writes before it
  publishes the copy.
- *The offset list.* An object with shaped fields lists its offsets into a buffer; each worker has its own
  (`rtOffsetsListIn`), and the single-threaded walks keep the global `rtOffs`.
- *Log bits for remembered objects.* They are set in a short serial pass before the workers start.
- *Counters.* Promoted bytes and counts are kept per worker and summed at the end.

**When it runs parallel: recruit once the work proves large.** Every minor starts on the coordinator alone.
Once it has handled `NOMU_GC_PARALLEL_MIN` roots and objects (4096 by default, about 50 µs of tracing) with
work left, it recruits the helpers; a minor that ends sooner pays for no wake. The nursery's size predicts
nothing here, since a minor runs when the nursery is full; the survivors decide the work, and the
coordinator's own progress measures them as they are found. Of 0 (recruit at once), 1024, 4096, 8192 and
16384, 4096 kept the median pause within 6 µs of one worker while giving up 0.15 ms at p90 against
recruiting at once (262.5.7.5). `NOMU_GC_PARALLEL_MIN=0` is a stress setting: every minor recruits at once and
takes every helper.

**Idle workers.** An idle worker checks the pool 64 times, then sleeps on the chunk count (1 ms at most). A
sharer wakes one sleeper, and only when one is asleep: the count goes up before the sleepers are read, and a
sleeper counts itself before a wait that rechecks the count, so no wake is lost. The chunk count sits on its
own cache line, apart from the pool's lock.
`NOMU_GC_THREADS=1` keeps every minor on one worker, deterministic in placement, for tests and comparison.
One trace serves both: with one worker it runs the same code with no helpers. The depth-first trace replaced
the Cheney scan on one worker first, and was faster (262.5.7.2).

**Testing.** The suite's `stress-parallel` value runs every minor parallel with every helper
(`gc_parallel_min: 0`), whatever its size, under `gc_verify` (which checks the heap after each minor); `--run-setting gc_parallel_min=0` runs
the whole suite that way, its carrier matrices at 1, 2, 4 and 8. `gc-parallel-shared` points thousands of
remembered objects and a stack array at the same young objects, so workers meet in the claim.

**Measure.** Each minor's pause (median and worst) and the collector's total CPU across workers, at 1, 2, 4
and 8 workers: binary-trees at depths 19 and 21, the enum array benchmark (`practice/gen/enum260`), and the
actor benchmarks, whose mutators run on several carriers.

### 11.8 Aging (Built)

A minor keeps a survivor in the nursery for up to `NOMU_GC_AGES` more minors before promoting it, with its age
kept by the block it sits in (generational ZGC's ages per page; V8 keeps one age by address). Task:
[262](../plans/tasks/262-collector-gaps.md) 262.5.3.3. The measurement behind it (262.5.3.2): on binary-trees,
nothing promoted two or more minors before a major survives it, and about 70% of what the last minor promotes
is dead at the major just after; one age keeps about two-thirds of promotion in the nursery, two about 85%.
Ages 0 is today's promote-all, kept as a setting.

**Block states.** Eden blocks stay `NURSERY` (4), the only blocks a mutator's TLAB takes. Survivor blocks of age
1 and 2 are new states 5 and 6. At a minor's start each young block becomes a source with its age: eden → 3
(the state the minor uses today), age 1 → 7, age 2 → 8. `rtMinorClaim` reads the source's age from its state.
A survivor of age a goes to a survivor block of age a + 1 while a < ages, and to mature space otherwise. At the
minor's end the source blocks (3, 7, 8) are reclaimed whole, as eden blocks are today, and the survivor blocks
this minor filled keep states 5 and 6, to be the next minor's sources. A major treats survivor blocks as it
treats eden blocks: its sweep sets every block's state from its line marks, so after a major nothing is young.

**Copying.** Each worker record gains a survivor cursor per age, beside its mature cursor. A survivor cursor
takes only clean blocks (the free list, then never-used blocks; no recyclable holes, since a survivor block
is reclaimed whole) under `rtCopyLock`, sets the block's survivor state there, and is reset at every minor's
end: a block it left part-filled becomes a source next minor. Survivor copies mark no lines and set no log
bit: they are young, the barrier skips stores into them, and the next minor reaches them as it reaches eden.
The workers' ownership rules (§11.7) are unchanged: each survivor block belongs to the worker that took it.

**Nursery accounting.** Survivor blocks count against the nursery reserve: after a minor, `nurseryUsed` is the
survivor blocks it filled, and eden gets the rest. A minor may fill at most an eighth of the reserve with
survivors; past that its survivors are promoted (HotSpot promotes on survivor overflow the same way). Against a
quarter, an eighth promoted less on binary-trees depth 19 (12 majors to 33, CPU 790 → 535 ms) and matched or
beat it on depth 21 and the enum tree, at a higher peak on depth 21 (292 → 319 MiB, the mean unchanged). The room
check (`rtGenCollect`) is unchanged: what a minor copies is still at most the nursery's live part.

**Remembered set: old-to-young pointers that outlive a minor.** With promote-all a minor leaves nothing young,
so the remembered set starts empty after it. With aging, two kinds of old-to-young pointer survive a minor,
and the next minor must find them:
1. a remembered mature object that still points at a survivor after its slots are forwarded;
2. an object promoted this minor with a child that stays a survivor.
Large objects and stacks are scanned every minor, so they need nothing. When a worker scans an old object
(a remembered one, or a copy in a mature block), each slot it forwards checks whether the new target sits in
a survivor block; an object with such a slot goes on the worker's carry list. At the minor's end the
coordinator joins the carry lists into the carried set and sets each carried object logged, serially (a log
byte can span two workers' objects); the next minor's remembered set is the drained mod-buffers plus the
carried set. A logged object is not remembered again by the barrier, so it is never listed twice. A carried
object that has died is still scanned, which keeps its survivors alive until they age into mature space and
it stops being carried: conservative, bounded by `ages` minors. A major empties the carried set, since after it
nothing is young. Checking a slot's target costs a load from the block table, made only for old objects and
only with ages above 0.

**Message pool.** A minor scans only the messages sent since the last collection (the young lists), because
"the collection after its send promotes all it references" (`msgpool.nomu`). With aging that no longer holds.
At the minor's end, `rtMsgYoungReset` keeps on its list each message that still references a survivor, and
resets the rest as today.

**The heap verifier.** Before a minor (rule 1): a mature object pointing into an eden or survivor block must be
in the remembered set, the carried set included. After a minor (rule 4): no reachable object sits in an eden or
source block; survivor blocks are allowed. After a major: nothing in an eden or survivor block.

**Unchanged.** The write barrier and its elision (every mutator allocation is still young); the forwarding
protocol and the parallel minor's work sharing; majors, beyond treating states 5 and 6 as young.

**Settings and measures.** `NOMU_GC_AGES` (0–2; 1 by default: on binary-trees one age measured as well as or
better than two, since what survives one extra minor mostly survives a second, 262.5.3.4). Report counters
for the bytes kept young and the objects carried per minor. The survival curve (262.5.3.2) re-run with aging
shows what promotion is left. Tests: a suite value with ages 0 beside the default, and a fixture whose objects
survive one, two and three minors while held from a remembered mature object, from a parent promoted ahead of
them, and from a queued message, each read back after the minors; every stress value runs with aging on.

### 11.9 Parallel major marking (Built)

The major's trace runs on the parallel minor's machinery (§11.7): the same job (`rtMinorJob`), workers (the
coordinator and the carriers parked at the stop), root claiming, chunk pool, termination, recruiting and
growth, with the job's mode word (+104) set to major. Task: [262](../plans/tasks/262-collector-gaps.md) 262.6.
Majors cost the enum tree about 36% of its wall time and binary-trees depth 21 about 7%, nearly all of it the
trace (262.6). Built: on binary-trees depth 21 majors went 155 → 41 ms a run (longest 54 → 16 ms), on the
enum tree 109 → 52 ms (longest 36 → 8). Concurrent marking is LXR's backup trace, designed with LXR
([127](../plans/tasks/127-lxr-collector.md)).

**The claim (`rtMajorSlot`).** Where the minor claims only young objects and copies each, the major claims
every reachable object once, and the worker that claims it scans it (`rtMajorScanObj`), marking its lines:
- an object in a defrag source (block state 3) is claimed as the minor claims (busy, copy, publish forwarded;
  `rtMajorClaimSource`), its copy's header carrying this cycle's mark, and the log bit under the generational
  plan;
- any other object (in place, large or immortal) is marked with a plain load and store of its header, this
  cycle's mark and, for an in-heap object under the generational plan, the log bit. No mutator runs and nothing
  else writes that header, so two workers racing on it write the same word; the race costs at most a second
  scan, which finds the children claimed. A compare-and-swap per object made the trace 2.5× slower on one
  worker.
Line marks are byte stores of 1, so two workers marking lines of one block agree. The heap's bounds, the mark
value and the log bit are read once per trace and passed down, and a fixed-layout object's slots take the
in-place path written out in the scan, with the work stack's base and capacity in locals; arrays and defrag
sources go through `rtMajorSlot`. With two calls per slot and those values reloaded in each, one worker ran the
trace at 1.7× the serial one's time; with one call per slot, 1.3×; written out, 1.17× (binary-trees depth 21)
and 1.18× (the enum tree).

**Copy room.** Each worker copies through its own cursor into blocks past every used one
(`rtSetupCopyAllocator`), so a parallel major leaves up to one part-filled block per worker beyond what the
serial one would. When a copy finds no room the object is marked in place instead: its header goes back to
unforwarded with this cycle's mark, and the sweep, which works by line marks, keeps its block as recyclable.

**Roots and team.** Roots are the stack slots only: the major reaches large objects by tracing and sweeps the
unreached. The team is one helper per `rtMajorBlocksPerHelper` (128) blocks of the last major's live set (the space's
`liveBlocks`); the last minor's copies say nothing of a major's size. 128 against 64: 9–37 ms less CPU on the
enum tree and binary-trees depth 19 at 4 and 8 carriers, the same wall time. The minor's sizing is left as it was.

**Unchanged.** Source selection, the sweep, the large-object sweep, heap sizing; the single-root collectors
(`rtImmixEvacMark`, used by `rtImmixEvacCollect` and `rtImmixCollectDefrag`) stay serial. Recording builds count
survival by age per worker (`rtAgeLiveOn`, worker record +200) and add the counts up after the trace: one
shared atomic counter per object more than doubled the recorded major pauses at 5 workers.

### 11.10 Large objects in the parallel collectors (Built)

Task: [262](../plans/tasks/262-collector-gaps.md) 262.5.4. A program that builds large arrays by appending
(`practice/gen/enum260`: 2M-element arrays rebuilt 5 times, each round's array growing through doubling buffers)
ran the generational plan at 2.7× `gc_immix`'s build time with 16 MiB arrays. Two causes, both fixed:

**A major run for a large allocation counts it live.** A large allocation that does not fit under L runs a major
(the large-object path in `rtTlabAlloc`). The major sized L from the live set alone, so the object it ran for
landed past the new L at once, and the next nursery-full escalated to a major wherever the program stood, here
with two rounds' arrays live (96 ms against 31). The allocating carrier adds the object's blocks to the space's
`pendingLarge` (descriptor @72) before it raises the major, and `rtHeapResize` counts them with the live set and
clears them. `gc_immix` escaped the overshoot only by its L, which has no nursery taken from it.

**Large buffers are scanned in slices.** A buffer of more than two slices' elements (`rtSliceElems`, 4096) is
scanned a slice at a time, each slice a work-stack entry of its own, so the team shares it; scanned whole it was
one worker's work, in the minor's large-object walk and in the major's trace alike, with the rest of the team
idle until its children were shared. The scan that reaches the buffer handles its header's pointers and pushes
its slices (`rtPushSlices`), slice 0 on top. A slice entry is the buffer's address plus (k + 1) × 2^47: addresses
lie below 2^47 (a buffer above it is scanned whole), so an entry at or past 2^47 is a slice, and sharing and the
pool move it as any other word, with no allocation. A buffer that would need more than 65535 slices takes larger
ones, which keeps the entry below 2^63. Only large objects are that long; a heap buffer fits a block.

Built, best of 5 builds (ms):

| program | before | sizing | and slices | `gc_immix` before | `gc_immix` with slices |
|---|---|---|---|---|---|
| 16 MiB arrays (`option`) | 714 | 568 | 98 | 261 | 54 |
| 16 MiB arrays (`two`) | 704 | 552 | 96 | 252 | 55 |
| 32 MiB arrays (`shape`) | 256 | 235 | 51 | 259 | 50 |

Majors 31 → 3 ms, minors 94 → 14 ms; collector time over the run 553 → 77 ms. The slice check costs one compare
per popped object: binary-trees, the enum tree and Richards within noise. What remains between the plans is the
minors' copying of the boxes, all live, which `gc_immix` never copies. Young large objects (a minor freeing the
large objects allocated since the last collection that it does not reach, as MMTk's nursery large-object space
does) would stop the minor scanning dead growth buffers; not built.

### 11.11 Counting a buffer's holders (Built)

Copy-on-write collections ([276](../plans/tasks/276-copy-on-write-collections.md)) mark a buffer shared when a
copy creates a second holder, and the mutator never clears the mark. A collection reaches every reference to the
objects it moves or marks, so it counts the holders of each shared buffer up to two and clears the mark where it
finds one (`c-types.md` §3.7). Header bit 40 carries the count during a collection.

- **Heap slots count, roots count as two.** A field or element is one holder. A root slot can stand for several
  variables, since the compiler keeps variables holding the same value in one place (`let y = x` is one value
  in LLVM), so a root counts as two. A buffer held by one field or element and no root is restored; a buffer a
  local holds keeps its mark. `rtMinorForward` and `rtMajorSlot` take `rooted`: true in the root loop, false in
  every scan.
- **The minor** (`rtMinorClaim`): the worker that copies a shared buffer reached through a heap slot gives the
  copy a header with the shared bit clear and bit 40 set (`rtCowFirstReach`); every later reference reads the
  forwarded copy and, finding bit 40 and no shared bit, sets the shared bit with a compare-and-swap
  (`rtCowReachedAgain`). A root that copies keeps the shared bit. A copy of anything else clears bit 40, so a bit
  left from an earlier collection never counts.
- **The major** counts the same way. A buffer in the heap whose header carries the shared bit or bit 40 is marked
  with a compare-and-swap (`rtMajorCountShared`), since the plain store's race between two workers would lose a
  count and clear the mark of a buffer held twice; every other object keeps the plain store (§11.9), and the
  scan's written-out path sends such a buffer to `rtMajorSlot`. A defrag source counts as the minor does.
- **Outside the heap nothing is counted.** A large buffer and the static empty array keep their marks: the
  minor never moves them, and the major cannot tell a large object from an immortal one without walking the
  large-object list. The empty array must keep its mark, or a mutation would write it.

Cost: no measurable change in instructions on binary-trees depth 20 (29.6–30.0 G across runs either way) or
Richards (8.25 G both).
