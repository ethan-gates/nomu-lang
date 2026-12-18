# Cross-module inlining & inlinable stdlib

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:**
`perf · frontend · codegen · modules` · **Size:** L · **Status:** done (182.1–182.4) ·
**Source:** split from the String-performance investigation ([121](121-string-utf8-model.md)) and the scattered
inlining mentions in [148](148-ssair-optimizer-tier.md) / [100](100-modules.md), which left the module-boundary
inline story unowned.

## What

A call to a small function of another module inlines in optimized builds, as a call within the module does. The
`Inline` pass ([148](148-ssair-optimizer-tier.md)) sees only the module's own functions, so a call to an imported
non-generic function stays a call; an imported generic inlines only because release builds specialize it locally
from its `.bir` template ([100](100-modules.md) §100.5).

## Measured cases

- **Range loops.** A `for i in 0..<n` loop in a program's module calls the prelude's `RangeIterator.next` on every
  pass, and `Int`'s `..<` and `Range.iterator` once per loop: 500 million passes of `t = t &* 31 &+ i` take 0.91 s,
  against 0.39 s for the `while` it stands for (release; [117](117-loop-improvements.md) 117.1.5). An array loop
  matches the `while`, since `ArrayIterator<T>` is generic and specializes in the module that uses it.
- **The `bytes` kernel** (`benchmarks/loop_kernels`, from [245](245-loop-strip-mining.md)) reads a string byte by
  byte through `String.byte(at:)` and `String.count`, which stay calls across the module boundary. Its loop keeps its
  poll in place (strip mining needs a loop without calls) and does not vectorize: 14% behind the no-poll build on
  `tools/loopbench.py`.

Both are calls written in source to small prelude functions. The `StringBase` operations under `count` and
`byte(at:)` already expand inline in the egress (`__string_count_int`, `__string_bytepointer_rawptr`).

## Design (agreed)

- **Which functions ship a body: a size rule.** A non-generic function ships its body when an importer can call it
  and the `Inline` pass would inline it (`Inline.shape`: one block of at most 12 instructions, or several blocks of
  at most 40), measured on the producer's SSAIR. An importer can call a `package` or `public` function and every
  member of an exported type. The module's non-exported functions a shipped body calls ship with it under the same
  rule; a body that calls one too large to ship, or names a type the module does not export, stays home, since an
  importer has no symbol or layout for it. Go chooses the same way (its export data carries the bodies its
  inlining budget admits). The rule needs no annotation; one can come later if a case needs it (`syntax.md`,
  Attributes).
- **Body form: NOIR, in the `.bir`.** The bodies travel as the generic templates do: references to the module's
  own declarations origin-keyed (`BodyExport.swift`), injected into the importer's NOIR before mono, lowered and
  inferred there. A method ships inside its type's declaration, which carries the type's fields and only the
  shipped methods.
  - **Written beside the `.nmi`.** The size rule reads the producer's SSAIR, so the `.bir` is written after
    lowering, with the `.nmi`, where it was written after sema. When a dependent can start is unchanged: jobs run
    one at a time and publish when they end, and [217](217-build-graph-granularity.md)'s decided boundary has a
    dependent wait for the whole interface, whose `.nmi` follows module inference. Should 217's partial-input
    refinement (a dependent starting on the `.bir` alone) ever be built, this placement is one of its costs: the
    `.bir` moves from about 11% of a library's compile to just before the `.nmi` (about 34%, 217.1).
  - **Weighed and set aside:** sizing on NOIR at the end of sema (an estimate the importer's `Inline` pass corrects,
    keeping the `.bir` at 11%, which no schedule uses); shipping SSAIR (needs a serialized SSAIR format, 148.8,
    unbuilt).
- **One copy for calls left uninlined (Swift's model).** The importer inlines imported bodies in its `Inline` pass;
  each imported body still called afterwards becomes a declaration again, so a remaining call is an ordinary
  cross-module call to the producer's symbol, and a binary holds one copy. Swift does this for `@inlinable`: its SIL
  optimizer inlines, then imported bodies return to declarations.
  - **Weighed and set aside: a local copy in each importer** (Rust's `#[inline]`). Rust needs it because LLVM does
    its inlining and inlines only bodies in the same LLVM module, and because a crate emits an `#[inline]` function
    only when it uses it. Our `Inline` pass runs on SSAIR before LLVM, after mono, and the producer always emits the
    symbol.
  - **An extension, if a measurement shows it pays:** hand the leftover bodies to LLVM as `available_externally`
    (clang's C `extern inline`), so LLVM's inliner, which runs after ours in `default<O3>`, also tries them and one
    copy remains. It needs the importer's compiled body to behave as the producer's does, so the settings that change
    behavior must match between the two modules.
  - **What LLVM's inliner does that ours does not:** a per-call-site cost after simplification (148.3's cost
    model would bring it here), calls the egress creates (the runtime calls of [284](284-inserted-runtime-calls.md)),
    target costs and profile data. Ours runs before escape analysis, stack promotion and scalar promotion, which
    need the body in the caller; LLVM's runs after them.
- **Optimized builds only** (from 117.1.5): `opt.inline_imports`, on in `release` and off in debug (configs
  `inline_imports`, `no_inline_imports`). It gates both sides: a library ships the bodies, and an importer inlines
  them. Debug builds keep the calls, as Swift's and Rust's do. No loop-specific lowering, and no class of functions
  inlined in debug builds.
- **The job key covers a dependency's `.bir` only when the compile reads it** (`opt.mono` not `none`, or
  `opt.inline_imports`). A release library's `.bir` carries bodies and a debug one's does not, so a debug compile,
  which reads no `.bir`, keeps its key when a dependency's settings change.
- **Calls the compiler inserts into the runtime** (allocation slow paths, channel operations, traps) are created by
  the egress after the `Inline` pass, and are [284](284-inserted-runtime-calls.md)'s. The original third part of
  this task, inlining C runtime leaves without LTO, predates the runtime moving to Nomu.

## Work

- **182.1 Producer: ship small non-generic bodies.** **Done.** `shippedInlinable` (`src/driver/sources/
  InlinableBodies.swift`) selects them on the lowering before the optimizer passes, by `Inline.shape` (the pass's
  own rule, now shared), with the closure over non-exported callees to a fixpoint; a body that makes a closure or a
  fiber, sends to an actor, reads a global or takes a function's address stays home (`importerCanRebuild`). The
  `.bir` (format version 2) carries them in `inlinable`, apart from the templates, so a consumer reads them only
  when it asks (`parseBIRFile`); it is written beside the `.nmi` under `opt.inline_imports`. The prelude ships 36
  bodies, `Range.iterator`, `RangeIterator.next`, `Int.$range`, `String.count`, `String.byte(at:)` and the
  operators among them. The key change above came with it (`JobKeyer.key`); `--explain` says a dependency's `.bir`
  is "now read" or "no longer read" when the setting flips. Tests: `inlinable_bodies_tests` (the size rule, the
  closure, what stays home), `testInlinableRoundTrip`, `testUnreadBodiesStayOutOfTheKey`, and the `--explain` case.
- **182.2 Importer: inline imported bodies.** **Done.** Under `opt.inline_imports` (with `opt.inline`) a module reads
  its dependencies' `inlinable` lists with their templates, reaching the modules those bodies name as the templates
  do (`reached`), and injects the ones its own code names, and what those name in turn (`selectInlinable`; a method
  goes with its type when the module names the type). `injectInlinableBodies` (`src/midend/sources/
  InlinableInjection.swift`) adds a free or static function as `origin@name` and a method to its imported type's
  declaration, so calls keep their names (`origin@twice`, `origin@Int.$range`, `m:origin@Counter:next`); a local and
  an imported mutating method's call already have one shape (`call m:T:tick(%addr, %addr)`). `DropImportedBodies`
  runs right after the `Inline` pass; the egress reads the module without the bodies (`withoutBodies`), since it
  would otherwise declare an injected method or static, met through a witness, under this module's name. The
  injected free and static functions join the egress's imports, so a call left to a non-exported callee binds to the
  producer's symbol, which has external linkage.
- **182.3 Tests.** **Done.** `inline_imports` (a library with a mutating method, a function with a private callee, a
  recursive function and one too large to ship; the importer's range loop, `String.count` and `byte(at:)`):
  `inline-imports-release` (the importing object references and defines none of the inlined functions; it calls the
  recursive one and the private callee, left by the inliner, and the one too large to ship), `-release-stress`,
  `-release-off` (`inline_imports: false`) and `-debug` keep every call. Unit: `testSelectionFollowsWhatTheModuleNames`,
  `testInjectionAndTheEgressView`.
- **182.4 Measure.** **Done.** The acceptance check is met: 500 million passes of `t = t &* 31 &+ i` in an importing
  module take 384 ms with `for i in 0..<n` and 383 ms with its `while` (release; 893 ms for the range loop without
  182.2). The `bytes` kernel (`tools/loopbench.py --iters 15`, configuration `no-inline-imports` added): 124.0 ms
  with the calls, 72 ms inlined (−42%), 65 ms with no polls. Its loop is call-free on the hot path but keeps its
  poll every pass: the byte read makes the string's base a tracked pointer through an empty inline asm
  (`asm "", "=r,0"`), which `LoopPolls` counts as a call it cannot keep (`blocksStripMining`), so the loop is not
  strip-mined ([117](117-loop-improvements.md).2.6 has since admitted the marker: `bytes` 65 ms, the no-poll build's); it
  also reloads the string's home word, volatile, every pass ([178](178-runtime-gc-performance.md).2).
  [117](117-loop-improvements.md).3 rewrites the kernels with `for … in`.
- **Found:** the `Inline` pass's single-block splice inlines no call inside the body it splices in, so `twice`'s calls
  to its private `scale` stay calls in the importer (to the producer's copy). The same holds within a module; it is
  [148](148-ssair-optimizer-tier.md).3's.

## Dependencies & relationships

- **Builds on [148](148-ssair-optimizer-tier.md)**: the `Inline` pass and its caps; 148.3's cost model applies to
  imported bodies once built. 148 owns intra-module inlining; 182 owns the cross-module half.
- **Extends [100](100-modules.md)**: the `.bir`, its canonicalizer and injection.
- **[217](217-build-graph-granularity.md)**: the interface boundary the `.bir`'s placement rests on; the key change
  above is a step toward its keys over what a compile reads.
- **[171](171-modules-cleanup.md).8**: a shipped body that calls into a module the importer does not import. The
  measured cases reference only the prelude and `core`.
- **[179](179-value-level-gc-classification.md)**: the addrspace-across-calls wall that non-inlined cross-module
  calls hit. Inlining avoids it for the inlined callees; 179 dissolves it for the rest.
- **[284](284-inserted-runtime-calls.md)**: the runtime calls the egress inserts.

## Refs

[121](121-string-utf8-model.md) (the String-perf investigation that surfaced the gap); [148
§148.3](148-ssair-optimizer-tier.md) (intra-module inliner); [100](100-modules.md) (`.bir`); Swift `@inlinable`
(serialized SIL, imported bodies returned to declarations after optimization), Rust `#[inline]` (a local copy per
codegen unit), Go's export data (inline bodies chosen by budget), clang `available_externally`.
