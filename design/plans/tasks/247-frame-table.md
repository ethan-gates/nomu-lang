# Frame table: per-function frame descriptions that survive the link

**Avenue:** Risk · **Type/Lifecycle:** `correctness · built` (driver link step + codegen + both
stack walkers) · **Size:** L · **Status:** done (247.1–247.7); implementation child of
[194](194-gc-frame-metadata.md) · **Source:** 194's decision (F2 in `internals/frames-designs.md`)

## Deliverable

The frame table F2 in production: one entry per function, in its own section atom so the linker drops it
with its function, found from a return address through a sorted index, built from LLVM's stack maps at code
generation. It replaces [195](195-link-time-gc-frame-index.md)'s index over the concatenated
`__llvm_stackmaps` blobs. The runtime's readers (the collector's walk and the copier's) read only it.

## What it must meet

From the contract (`internals/frames-contract.md`):

- **T1.** An entry is dropped with its function when the function is dead-stripped or folded away, and is
  found from its code address. Today every function with statepoints ships, and folded duplicates keep
  records bound to the kept copy (240, problems 16–18).
- **T2.** Lookup costs no setup at launch or first collection, within 195's budget (under 1 ms of setup
  for a 2M-line program).
- **T3.** Each image carries its own table, found from a code address.
- **R3.** Shapes are named with their locations and resolve across separately compiled objects, retiring
  the per-compile shape ordinals and their side tables.
- **R8, only if the stack check moves into the prologue.** Each function's entry would name the kinds of its
  arguments in registers. [104](104-fiber-stack-strategy.md)'s check runs after the prologue, so it needs
  none today.

## Design

**What the linker does (247.1, ld-1267, `-dead_strip`).** Probed with hand-written objects:

- An atom in a `live_support` section is kept exactly when an atom it references is live. An entry that
  references only its function is dropped with it. An entry that also references a shape descriptor is kept
  through the descriptor and then keeps its dead function alive, so an entry must reference its function
  alone.
- An atom referenced only from a kept `live_support` atom is kept, and dropped with it otherwise. So a
  function's record can sit in a regular section, reached from its directory entry, and reference shape
  descriptors freely: a dead function's record and any descriptor only it used are dropped too.
- Where a function has copies in several objects, the linker binds every reference to the copy it keeps,
  every copy's entry included. Which copy it keeps does not follow link order: of 134 runtime functions
  copied into a fixture's module (`rt_prelude`), 54 kept the second object's copy. An entry named after its
  function with the same strength did not follow the function either, so entries carry no names and the
  link step picks them by object, from the link map.
- Identical plain functions are not folded together.
- Self-relative 32-bit offsets need no fixups at load, so both sections are in `__TEXT`: no dirty pages and
  no work for dyld. A relocation names a symbol of the object's table, so each offset is taken against its
  atom's own linker-private label (`l_…`; `ltmp…` names collide with LLVM's section-start symbols).
- Directory entries come out in object order, and within an object in emission order, the same order as the
  code.

**Layout** (`src/llvmpasses/GCFrameTable.cpp`).

- **Directory** `__TEXT,__nomu_frmdir` (`live_support`): one 8-byte entry per function,
  `{ i32 function − here, i32 record − here }`.
- **Records** `__TEXT,__nomu_frmrec` (regular): per function `{ u32 length, u32 stack size (UINT32_MAX:
  dynamic), i32 x19 save offset from the frame pointer, u16 flags (base pointer; x19 saved with no frame
  record), u16 stops }`, then per stop `{ u32 return offset, u16 shaped roots, u16 roots }`, then each stop's
  locations: a shaped root `{ u32 descriptor type-id, i32 slot }`, a root `{ i32 base slot, i32 derived
  slot }`. A slot is its offset times 4 plus its base register (SP, x29, x19). 8 + 8k bytes per stop with k
  roots, against LLVM's 16 + 12(3 + 2k) plus live-outs. A type-id is a link-time value
  (`descriptor − section$start$__DATA$__nomu_descs`), so shapes resolve across objects (R3).
- A function has an entry when it has stops, saves x19 or uses a base pointer. The length bounds a lookup,
  so a pc in a function with no entry finds none.

**Producer.** A `nomu` GC strategy (statepoint-example's settings; `UsesMetadata`, without which the
AsmPrinter asks for no printer) and its `GCMetadataPrinter`. LLVM's AsmPrinter passes the printer the
module's `StackMaps` and skips `__llvm_stackmaps` when it returns true. Functions keep `statepoint-example`
through optimization and the statepoint rewrite, since LLVM's optimizer treats that name specially
(`canBeFreed`), and `nomuUseGCFrameTable` renames them before code generation. It also moves the shape table
(ordinal → descriptor) into module metadata, so no object carries it. The printer adds an
`AsmPrinterHandler` that reads each function's frame as it is emitted (x19's save slot against the frame
record's; x19 reserved means a base pointer) and labels its end. It checks every root slot's base register,
which the link step did before.

**Link step** (`FrameDirectory.swift`). The link writes a map. The step keeps an entry only when the map
puts it in the same object as the function copy the linker kept, checks that each function starts past the
end of the one before, and when it dropped entries or the order differs, rewrites the directory sorted and
fills the leftover slots with copies of the last entry. The linker's signature is redone as before.

## Phases

- **247.1 — the linker's behavior.** Done (above).
- **247.2 — the producer.** Done: the strategy, the printer, the rename, the location checks. Checked against
  LLVM's own stack maps (both emitted, a scratch mode since removed) on five binaries, debug and release, a
  folded generic among them: every stop's return offset, root slots and frame size matched.
- **247.3 — the x19 facts, from code generation.** Done: the handler above. On the same binaries every
  function's x19 save and base-pointer flag matched the facts the link step read from `__unwind_info`, whose
  ranges merge neighbouring functions with one encoding (the lengths now come from end labels).
  `UnwindFacts.swift` is gone.
- **247.4 — the link step.** Done: the map filter, the order check and the rewrite. The reserved section and
  the blob scan are gone.
- **247.5 — the readers.** Done: `rtFrameEntry`/`rtFrameFind` (a binary search on the directory, then the
  record's stops), the walks (`rtWalkFrom`, `rtCollectRoots`), the copier's x19 adjustment and
  `rtX19AtAnchor`. The startup check for a missing index is gone, since the table needs no post-link step
  to be complete. Builtins `Runtime.gcFrameTableBase`/`gcFrameTableSize` replace `gcStackmapBase`,
  `gcStackmapSize` and `gcFrameIndexBase`.
- **247.6 — tests and costs.** Suite and costs below. Tests:
  - Build test `testFrameTableSurvivesTheLink`: no `__llvm_stackmaps` and no index, a sorted directory,
    correct collection with roots in two modules' frames, and an unused function with stops dropped (its
    marker string is gone from the binary).
  - Unit tests `//src/driver:frame_directory_tests`: a directory in order is left alone, one out of order is
    sorted with each record kept, and of a weak function's copies in two objects only the kept copy's entry
    stays, in either link order.
  - `mark-verify` and `mark-verify-arr` print one line per descriptor type; descriptors only dead functions
    or the shape table used are now stripped, so their expected output lost lines.
- **Suite:** full tier 4225/4225 three rounds running; the stress run (`gc_parallel_min=0`, `gc_verify=1`)
  708/708; the fast tier moving stacks at every resume (`stack_move=1`) 707/708, the one failure
  (`gc-dense-fields-release`) also failing with compilers from before 247 and moved to 194.1.
- **Costs** against the `serial-major` snapshot (five days older, so code size includes a little of 262's
  later runtime work):

  | program | file | code | GC tables |
  |---|---|---|---|
  | binary_tree (release) | 350 → 179 KB | 208 → 113 KB | 66.7 → 6.5 KB |
  | gc_roots_across_modules | 369 → 191 KB | 208 → 113 KB | 64.3 → 5.9 KB |
  | richards (release) | 369 → 198 KB | 213 → 117 KB | 72.2 → 7.0 KB |

  The code halves because unused runtime and stdlib functions with stops are now stripped. Richards runs at
  the same speed (540 against 537 ms median, a tie).
- **247.7 — retire.** Done: 195's index format and `FrameIndex.swift`, the shape tables in objects, the
  section builtins. `tools/stackmap-count.py` and `tools/frame-stackaddr-asm.py` read the table.

## Dependencies

- Replaces 195's index (195 is done; its suite cases carry over; its build test is replaced).
- Closes [229](229-dead-strip-safepoint-code.md): unused functions with stops are now stripped.
- A prologue stack check (104, "Considered") would need R8's argument kinds from this table.
