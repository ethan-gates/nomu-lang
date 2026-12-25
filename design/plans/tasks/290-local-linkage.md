# Local linkage for functions no other object references

**Avenue:** Risk (the "faster than Swift/Go" perf substrate) · **Type/Lifecycle:** `perf · codegen · linkage` ·
**Size:** M · **Status:** 290.1 done (Richards 14% faster with the entry object's functions local); decided: every module, a check's owner by position; after [292](292-strip-mining-trip-division.md) · **Source:** [286](286-scalar-parameters.md).1, which found that LLVM's
interprocedural passes never see a user function.

## What

A function whose symbol no other object references gets LLVM's internal linkage. Today every user function has
external linkage; prelude functions are weak-ODR, and only the egress's own helpers (thunks, adapters, the
allocation and barrier code) are internal. `private` and `internal` functions are visible in their module only
(`modules.md`, *Visibility*), but other objects still reach some of them: a body shipped for inlining calls the
non-exported functions it needs, a generic specialized in a consumer calls its producer's helpers, and a test
module reaches its target's non-public API.

## Why

LLVM's interprocedural passes work on local functions only:

- **Inlining.** The inliner adds a large bonus for the last call of a local function, so a local function with one
  caller is inlined whatever its size, and a local function nothing calls any more is deleted.
- **Parameters.** Dead-argument elimination removes an unused parameter; argument promotion passes the values a
  function reads through a pointer parameter in place of the pointer.
- **Constants.** Interprocedural constant propagation and function specialization carry a constant argument into
  the callee.
- **[286](286-scalar-parameters.md)'s dead fields across calls** need the first two.
- **Compile time and size**: a local function inlined at every call is deleted before code generation.

## Design questions

1. **Which symbols other objects reference.** Public and package functions; the non-exported functions a shipped
   inlinable body calls ([182](182-cross-module-inlining.md), `InlinableBodies.swift`); a cross-module generic's
   helpers, called from a consumer's specialization under the producer's name; methods an importer's witness thunk
   calls; a test module's references to its target; the runtime's references to the prelude; `main`.
2. **Where the rule lives**: the egress, at declaration, from what the module exports and ships.
3. **References inside the object** (witness tables, closures, actor and fiber thunks, value witnesses) keep working
   under local linkage; a check that none names a symbol another object defines.
4. **Symbol names after linking**: debug info, the frame table and the fault handler's backtrace read them; 262.3
   keeps an executable's local symbols.
5. **Measure**: release kernels and benchmarks, compile time, binary size.

## Survey (290.1)

What references a user function from another object:

- **Exports.** A `package` or `public` function, and every member of an exported type (an exported type exports
  all its members). Calls from other modules name the producer's symbol (`externalFuncNames`, imported methods).
- **Shipped inlinable bodies** ([182](182-cross-module-inlining.md), `InlinableBodies.swift`). A shipped body's
  non-exported callees ship with it; the importer inlines them and then drops every injected body
  (`DropImportedBodies`), so a call left standing names the producer's symbol. Every shipped function, exported or
  not, keeps external linkage.
- **Generic templates.** A `.bir`'s generic templates ship with the non-public callees they reach, and the consumer
  emits those itself under the producer's origin-keyed name, weak-ODR. The producer's own copies may be local.
- **Test modules.** A module reached through a `test import` is built white-box, and the test module calls its
  non-public functions by symbol (`modules.md`, *Tests*: "non-public symbols already carry external linkage in the
  target's object"). The build knows such a module (`CompileJob`, the white-box interface).
- **The runtime and the entry.** `main` and each module's init function; prelude functions stay weak-ODR.
- **Inside the object**: witness tables and thunks, closures, actor and fiber thunks, value witnesses and
  dictionaries take addresses within the object, which local linkage keeps.

## Measured case (290.1)

A prototype gave every function of an executable's entry object local linkage, but `main` and the init function.
Release, one carrier, interleaved, median of 11 (21 for `loop_kernels` and Richards), outputs alike:

| program | functions emitted | time |
|---|---|---|
| `practice/gen/richards` | 28 → 13 | 474 → 401 ms (−15%; 487 → 419, −14%, over 21) |
| `benchmarks/loop_kernels` | 21 → 11 | `sieve` +4%, `spectral` +6% (3.1 → 3.2 ms), `matmul` +1.6%, `insertion` −3.7%, the rest within 1% |
| nine other benchmarks | at most 2 fewer | within 0.4% |

- **Richards.** The scheduler's task methods and helpers, each with one caller, are inlined into
  `Scheduler.schedule`'s dispatch loop; the functions left out of line take `fastcc`.
- **`loop_kernels`.** Each kernel has one caller, `main`, and is inlined into it. `sieve`'s size then reaches its loop
  as a constant, SCEV computes the marking loop's exit count, a division, and the strip miner divides each time the
  loop starts: [292](292-strip-mining-trip-division.md), which reproduces it on today's compiler with the size a
  constant. `spectral`'s and `matmul`'s changes come from elsewhere (neither gains a division); to diagnose once
  292 is in.
- **Binary size**: at most 416 bytes smaller; the runtime and standard library modules, unchanged by the prototype,
  hold most of the code.
- **Stack checks.** Argument promotion, which runs on local functions only, moves a function's body into a new
  function and deletes the old one without redirecting its uses, so the check placeholder's `!nomu.stack.owner`
  empties, the placeholder is dropped as an inlined copy, and `nomu-expand-stack-checks` fails the build ("lost its
  stack check", two Richards methods). Dead-argument elimination redirects uses and keeps the owner. The prototype
  took a placeholder with an emptied owner, in the entry block and not inlined (no `inlinedAt`), as the function's
  own.

## Decisions (290.1)

**Decided: 1B, every module, built in steps (the entry object, then libraries); and 2A, a check's owner by
position.** Libraries hold most of a program's code, and the survey gives the rule for which of their functions
another object calls; a mistake shows as a missing symbol at link, which the suite catches. Position covers both
ways LLVM replaces a function on local functions: argument promotion's new function, and function specialization's
clone, which needs the check it copied.

1. **Which functions are local.**
   - **A. The entry object only**: every function but `main` and the init function, unless a test module reaches
     the module. The prototype's rule.
   - **B. Every module**: a function that is neither exported, nor shipped for inlining, nor in a module a test
     module reaches; `main` and init functions excluded. A library's helpers become local too.
2. **A stack check's owner** when an optimization replaces a function.
   - **A. Position**: a placeholder in a function's entry block, not inlined (no `inlinedAt`), is the function's
     own whatever its metadata says; the metadata marks inlined copies. Covers argument promotion, and a clone
     that function specialization makes, whose copied check is the one it needs.
   - **B. By name**: `!nomu.stack.owner` names the function by an `MDString`, which argument promotion keeps
     (`takeName`). A specialized clone's copy names the original, so the clone fails the build.

## Work

- **290.1** Design, with a survey of every reference to a user function from another object, and a measured case
  first: a function with one caller that LLVM leaves out of line today. **Done** (above).
- **290.2** A stack check's owner by position (`StackChecks.cpp`: `owner`, `dropInlinedStackChecks`,
  `expandStackChecks`); a unit case for a function argument promotion replaces and one function specialization
  clones.
- **290.3** The entry object's functions local, but `main` and the init function, unless a test module reaches the
  module; measured on Richards and the kernels, with `spectral`'s and `matmul`'s changes diagnosed.
- **290.4** Libraries: a function local when it is neither exported, nor shipped for inlining, nor in a module a test
  module reaches; suite cases for a shipped body calling a non-exported helper and for a test module calling an
  internal function; measured.
- **290.5** Measure against the baseline: release kernels and benchmarks, compile time, binary size.
- **Acceptance:** 290.1's case faster; no kernel or benchmark slower; the full suite green, its multi-package,
  library and test-module cases included.

## Dependencies & relationships

- **After** [292](292-strip-mining-trip-division.md), whose defect makes `sieve` slower once its size is a constant.
- **Before** [286](286-scalar-parameters.md), which needs it for dead fields across calls, and
  [291](291-noalias-allocations.md), which comes after it in order: the code this inlines gives 291 more to
  separate.
- **Touches** `LLVMGenCallables.swift` and `SSAIRToLLVM.swift` (declarations), the driver's export and shipped-body
  summaries (`InlinableBodies.swift`, `CompileJob.swift`), [182](182-cross-module-inlining.md),
  [187](187-multi-package-builds.md).

## Refs

LLVM LangRef, linkage types; LLVM's inliner (`InlineCost.cpp`, the last-call-to-static bonus), `DeadArgumentElimination`,
`ArgumentPromotion`, `IPSCCP`, `FunctionSpecialization`.
