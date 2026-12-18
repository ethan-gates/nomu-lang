# Loops

**Status:** surface **Decided (2026-08-03)** — the home for Nomu's iteration construct
(syntax, semantics, lowering). Prompted as a prerequisite of the M9 · 8.4 GC substrate (the loop
back-edge is where the safepoint poll lives; `backend.md` GC backend substrate), but designed
on its own terms.

**Decisions (2026-08-03).** One pre-tested `while` loop (no `loop`/`repeat` alternate form);
`break` + `continue` (innermost only, no labels); a fiber or task started in a loop has no per-iteration join
(below). Keywords added: **`while`, `break`, `continue`**, and **`for`** for **`for … in`**, built: `for x in e` over a
`Sequence`, ranges `a..<b` (`plans/tasks/117-loop-improvements.md` 117.1, `plans/tasks/118-associated-types.md`),
lowered to this `while` (below).

Guiding principle (from `syntax.md`): **one canonical way to write each thing.** Resist a second
loop form for occasional convenience. Performance is a first-class goal — the lowering must give
LLVM a shape it can rotate, unroll, and hoist out of.

---

## Why now

Iteration today is only recursion. Real programs need a bounded, in-place loop, and 8.4 needs a
**back-edge** to hang a safepoint poll on — the canonical case for precise-root scanning (a GC
root held live across a loop-carried safepoint). Landing loops before 8.4.2 keeps that slice from
being left for later.

---

## Surface syntax — proposal

**Land one primitive: `while`.** **Decided (2026-08-03).**

```
while <cond> {
    <statements>
}
```

`<cond>` is a `Bool` expression; the body is a block with its own scope. That is the whole
construct. Rationale:

- **`while` is the irreducible loop.** Every other loop is sugar over it. "One canonical way"
  argues against also adding `loop { }` (write `while true`) or a C-style `for(;;)`.
- **`for … in …` waited for an iterator protocol — Decided (2026-08-03).** A `for` loop iterates a *sequence*,
  which needs a Range type or an iterator interface. Both now exist (the prelude's `Iterator` and `Sequence`), and
  `for` is built on them: see "`for … in`" below.

**`for … in`.** `for x in e { body }` iterates a `Sequence`. `e` is evaluated once; `x` is a `let` of its
`Element`, bound afresh on each pass (a closure in the body captures that pass's value) and scoped to the body. An
iterator is no sequence: a type that is its own iterator, as a channel is, returns itself from `iterator()`. The
checker lowers it to `while` (`ForLoops`):

```
let $seq = e
var $it = $seq.iterator()
while true {
    switch $it.next() {
    case .some(let x): body
    case .none: break
    }
}
```

A `break` or `continue` in the body is the `while`'s, since a `switch` is no target of either. An array loop
iterates the array's value at the loop's start: a mutation of the array in the body (a write to its buffer,
`c-types.md` §3) copies it once, and the loop goes on over the old elements. The loop's iterator holds the array
without marking it shared where it can (borrowed, or lent from a reachable place, `c-types.md` §3.5), so a mutation
after the loop writes in place.

**Control flow inside the body:** `break` and `continue`. **Decided (2026-08-03).** `break`
exits the innermost loop; `continue` skips to the next iteration.

- **No labeled break / multi-level break** — **Decided (2026-08-03).** It is the "second form for
  occasional convenience" the principle warns against, and nested-loop early-exit is rare enough
  to express with a flag or a helper function that `return`s. Additive to introduce later if real
  code demands it.

Everything below assumes this proposal; alternatives are in **Open questions**.

---

## Semantics

- **Condition re-evaluated each iteration**, before the body; false → the loop exits without
  running the body that iteration. Standard pre-tested loop.
- **Body scope.** The body is a block; `let`/`var` bindings introduced in it are scoped to one
  iteration and do not leak to the next or outward (mirrors `if`/`switch` block scoping already
  in the lowerer).
- **`break`/`continue` are statically bound** to the innermost enclosing loop; using either
  outside a loop is a compile error (sema).
- **Mutation and shareability** are unaffected — a loop introduces no new capture or task
  boundary. The existing mutation inference and `shareable` checks apply to the body as to any
  block.

### Concurrency inside a loop

A fiber or task started in a loop body has no join tied to the iteration (`concurrency.md` §8). `fiber f(i)`
overlaps across iterations, and fan-out is an array of tasks joined after the loop.

## Sema / typing

- `<cond>` must type as `Bool`; otherwise a diagnostic at the condition's span.
- Track "in a loop" during body checking so `break`/`continue` outside a loop are rejected.
- No new type rules; no interaction with generics/interfaces beyond the condition being `Bool`.

---

## IR representation

Add to `StmtKind` (`IR.swift`):

```
case whileStmt(cond: IRExpr, body: [IRStmt])
case breakStmt
case continueStmt
```

`break`/`continue` carry no target — they bind to the innermost loop, resolved structurally at
lowering (a stack of `(latchBB, exitBB)`). Mirrors how `ifStmt`/`switchStmt` already nest blocks.
The AST gets the parallel node in `AST.swift`, parsed by a `parseWhileStmt` alongside
`parseIfStmt`.

---

## LLVM lowering (`Lowering.swift`)

Standard four-block shape, which LLVM's loop passes recognize and can rotate/LICM/unroll:

```
        br %header
header: %c = <cond>; condbr %c, %body, %exit
body:   <statements>            ; continue → br %latch ; break → br %exit
latch:  <per-iteration spawn joins> ; [8.4.2: safepoint poll] ; br %header
exit:
```

- Push `(latch, exit)` on a loop-context stack for the body; `continue` → `br latch`, `break` →
  `br exit`; pop on exit.
- **Per-iteration spawn joins** at `latch` (and before a `break`'s `br exit`): join the spawns
  created in this body, then restore the enclosing active-spawn set — the block-scoped-join
  extension above. Save/restore `activeSpawns` around the body like `enterThunk` does for its
  other state.
- **Local scoping:** save/restore `locals` around the body (as `lowerIf` already does), so
  body-scoped bindings don't leak across iterations.
- **Debug info (8.3):** `setDebugLoc` on the header from the condition's span, and the body
  statements already self-locate. Stepping lands on the condition then walks the body in order.
- **The `latch` block is the safepoint site for 8.4.2** — a poll (protected-page load or flag
  branch) inserted just before `br %header`. Loops lower with the latch present but **no poll**;
  8.4 fills it. Forward-only dependency: nothing in loop lowering needs GC.

---

## Performance posture

Performance-first shapes three choices:

- **Clean loop shape.** Emit the header/body/latch/exit form so LLVM's canonicalization (loop
  rotation, LICM, unrolling, IV simplification) fires once the `-O` pipeline lands (8.5.3). Avoid
  spilling the condition or IV to memory where an `alloca` would block the mem2reg the optimizer
  wants — reuse the existing alloca-per-local pattern and let mem2reg promote it.
- **Cheap back-edge safepoint.** The per-iteration poll (8.4.2) is the loop's GC tax; it is the
  loop poll at the loop header (a placeholder strip-mined and expanded in the LLVM pipeline), which M6 filled with the branch-on-flag poll
  (`runtime.md` §6; `backend.md`). Placement: a loop body that already **calls
  or allocates** hits a statepoint each iteration, so its back-edge poll is redundant → elide it
  there; a **call-and-alloc-free** loop reaches no statepoint on its own and **must keep** the poll
  (else a moving GC can't scan it and time-to-safepoint is unbounded). Scheduler fairness for a hot
  loop is handled separately by signal-based preemption, not this poll.
- **Minimal cross-safepoint liveness.** A GC pointer held live across the back-edge poll costs a
  reload; the lowering should not extend a managed reference's live range across the latch beyond
  what the source requires.

---

## Sequencing (relative to 8.4)

Loops are self-contained frontend + lowering work (8.2-class): lexer keyword, parser, AST, sema,
IR node, `Lowering.swift`. They depend on nothing in 8.4 and lower to plain branches with no
safepoint. 8.4.2 then inserts the back-edge poll into the latch. No circular dependency; the only
cross-cutting piece is the block-scoped spawn join, which is loop-owned frontend/runtime work,
not GC. Recommended order: **loops (this doc) → 8.4.0 spike → 8.4.1–8.4.4.**

---

## Resolved (2026-08-03)

- **Keywords** — `while`, `break`, `continue`. **Decided.** (`loop`/`repeat` alternates rejected;
  `while` is conventional and pairs with a future `for … in`.)
- **`for … in` timing** — deferred until a Range/iterator surface existed; now agreed with associated types
  (`for x in e` over a `Sequence`, `a..<b`; 117.1), built after 118.1–118.2.
- **Labeled / multi-level break** — **Decided: no.** Innermost-only; additive later if needed.
- **Fibers in a loop body** — no join tied to the iteration (see "Concurrency inside a loop" above).
