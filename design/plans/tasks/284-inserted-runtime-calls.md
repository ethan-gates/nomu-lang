# Inlining the runtime calls the compiler inserts

**Avenue:** Risk (perf) · **Type/Lifecycle:** `perf · codegen · runtime` · **Size:** M · **Status:** measurement-gated:
no case measures a gap · **Source:** split from [182](182-cross-module-inlining.md), whose original third part was
inlining the C runtime's leaf operations without LTO.

## What

Some operations in a program become calls into the `runtime` package that the source never names: an allocation
past the inline fast path (`rtTlabAlloc`), `rtRememberStore`, the channel operations (`rtChanSend`,
`rtChanReceive`, …), `rtCopyNote`, and the traps (`rtBoundsTrap`, `rtOverflowTrap`, …). The egress creates them while
it writes LLVM IR, after the `Inline` pass has run, so that pass never sees them; LLVM sees only declarations, the
runtime being another module. This task makes the hot ones inline when a measurement shows their cost.

## Where it stands

- The runtime is Nomu (`src/stdlib/runtime/`), apart from the assembly floor (`rtasm_arm64.s`, context switch and
  fiber start). No C remains for the LTO question 182 first asked.
- The hot cases are already expanded by hand in the egress: `String`'s byte reads (`StringBase` `count` and
  `bytePointer`) and the allocation fast path (`opt.inline_alloc`).
- What remains are slow paths, cold traps and the channel operations; the channel operations are the warm ones.
  Calls into MMTk (Rust) and libc are reachable only by cross-language LTO.

## Candidates

- **Bodies to LLVM:** hand LLVM the runtime functions the egress calls as `available_externally` bodies, so its
  inliner may take them while one copy stays in the runtime's object (182's extension, applied to the runtime).
- **Calls in SSAIR:** lower the operation as an SSAIR call to its runtime function, before the `Inline` pass, so
  182's mechanism inlines it as any imported call.
- **Egress expansions:** extend the hand-written expansions, through a table the egress reads, as `String`'s are.

## Trigger

A measured gap on a real workload: a channel-heavy benchmark whose send or receive call costs time beside Go's, or a
profile showing an inserted call on a hot path.

## Refs

[182](182-cross-module-inlining.md) (calls written in source); [237](237-handoff-primitives.md) and
[254](254-scheduler-performance.md) (channel and scheduler paths); `src/llvmgen/SSAIRToLLVM.swift` (where the calls
are created).
