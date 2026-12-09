# Operators as functions

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** L · **Status:** design in
progress (274.1): Q1, Q3–Q5 and overflow agreed; Q2, compound assignment, derived comparisons open · **Source:** [269](269-generic-language-features.md) 269.3;
`generics.md` §10.

## What

Every operator in a fixed set is a function. A type defines the operator functions it supports, `a + b` resolves
as a call to one of them, and a type without the function gets an error. No way to declare new operators.

Generic use follows: an interface requires an operator function like any other static requirement, so
`Equatable`, `Comparable`, `Hashable` and a numeric interface are prelude interfaces over these functions
(274.6 onward).

## Why

Without it there is no generic `max`, `min` or `sort`, and no `Set` or `Dictionary` ([124](124-generic-hashmap.md)).
Today every operator is a rule in `TypeChecks.binaryResult` over a fixed list of scalar types, so `String` carries
`eq` and `lt` methods, and user types such as vectors or big integers cannot use operators at all.

## Today

- Arithmetic `+ - * / %` on `Int`, `UInt8`, `UInt64`, `Double`; bitwise and shifts on the integers; `==` `!=` also on
  `Bool`; `<` `>` `<=` `>=` on the numbers; `&&` `||` on `Bool`; unary `-` `!` `~` rewritten to binary forms. Both
  operands must have the same type; a bare integer literal takes the other operand's type.
- No compound assignment (`+=`) and no stated overflow rule (integer arithmetic wraps in codegen).
- `Int` and the other scalars are cases of the compiler's `Type` enum and cannot be extended. `String` is a prelude
  struct around the builtin `StringBase`, byte-identical to it by the single-field-wrapper rule.

## Agreed

- **Q1. Spelling: functions named by the operator token.** `static fun +(lhs: Vec, rhs: Vec) -> Vec`, inside the
  type or an extension. The fixed operator tokens become legal function names; that is the one syntax addition.
  A prefix operator is the same token with one parameter (`static fun -(x: Vec) -> Vec`), so no `prefix` keyword
  is needed while there are no postfix operators.
- **Q3. `Int` is a prelude struct around a builtin.** `public struct Int { let value: Builtin.Int64 }` with its
  operator functions over builtin primitives, as `String` wraps `StringBase`; the same for `UInt8`, `UInt64`,
  `Double` and `Bool`. Precedent: Swift, Mojo and C# put the scalar in the library, Kotlin does in its surface;
  Rust and Go keep it in the compiler. Two rules keep its code identical to today's: a single-field scalar wrapper
  lowers to its field's type (the rule `String` uses, `LLVMGenLayout.structType`), and the front end maps the
  prelude struct to the compiler's scalar type as it hands code on, so the mid-end, the GC classification and
  bounds-check removal see `.int` as now.
- **Q4. `&&` and `||` stay built in on `Bool`; a lazily evaluated argument is written as a trailing closure.** The
  call site shows which arguments may not run: `precondition(i < n) { "index \(i)" }`, `o.unwrap { compute() }`.
  Swift's `@autoclosure` hides that. A closure costs nothing once the callee inlines.
- **Q5. Cost on scalars: direct lowering.** The meaning is a call. When a call resolves to a scalar's primitive
  operator function, the checker emits the machine operation directly, so debug builds and compile time pay
  nothing (the role of Swift's `@_transparent`). Generic code still dispatches through the function.
- **Overflow: Swift's rules** (also [122](122-numeric-semantics.md)). `+ - *` trap on overflow, and `&+ &- &*` wrap (three new tokens). `/` and `%` trap on
  a zero divisor and on `min / -1`. `<<` and `>>` are Swift's smart shifts (a count at or past the width gives 0 or
  the sign fill, a negative count shifts the other way); `&<<` and `&>>` mask the count. Today's integers wrap, so
  the runtime and stdlib code that relies on wrapping (hashing, random, the collector) moves to the `&` forms.
  Each checked operation is an overflow-flag branch; range facts (148) remove the provable ones.

## Open

### Q2. Operands of different types, with linear checking

**Patterns that use them.**
1. Scaling: `2.0 * v`, `m * v` (numeric and graphics code). The result type differs from one operand.
2. Points and distances: `instant + duration -> Instant`, `p + n` on pointers, `index + distance`.
3. Shifts by a count of another width (`x << n` with `n: UInt8`).
4. Container and element (`s * 3` in Python): rare.
5. Comparison across numeric types (`Int < Double`): Swift, Rust and Go all reject it.

**Why Swift's checking blows up.** Four things combine: operators are global names with many overloads (`+` has
over a hundred); a literal can be any type that accepts it; the expected type flows down into the operands; and
the solver backtracks across the whole expression. The choices multiply per operator.

**Mixed operands with linear checking.** C# finds operator candidates on both operand types and checks
expressions bottom-up; it allows mixed operands and has no such blowup. Kotlin does the same with a lookup on the
left operand and extension operators. The rules for Nomu:

1. **Candidates come from the two operand types only:** the operator functions declared in the left type and in
   the right type, extensions included. A declaration must take its enclosing type as at least one parameter
   (C#'s rule), so `static fun *(lhs: Double, rhs: Vec) -> Vec` lives in `Vec`, and `2.0 * v` needs no extension
   of `Double`.
2. **Operands are typed first.** The operator's choice never flows back into its operands, and the expected
   type never picks an overload.
3. **An exact match on both parameter types wins.** Nomu has no implicit conversions, so there is no ranking.
   Two different matches are an error naming both.
4. **An untyped literal or implicit member (`.none`) takes its type from the call.** Among the other operand's
   candidates, those whose parameter at the literal's position accepts it; one is chosen, several prefer the
   literal's default type (`Int`, `Double`), otherwise an error. When every leaf of a subtree is a literal, the
   expected type sets the literal type (`let b: UInt8 = 5 + 3`, as today), otherwise the defaults.
5. **Overloads that differ only in result type are a declaration error.**

Each operator does one lookup over the candidates of two types, with no backtracking, so checking time is linear
in the expression's size. `2.0 * v`, `v * 2.0`, `instant + duration` and `x << n` all work. Compared with Swift,
an overload chosen by the expected result type and a literal that fits several non-default candidates are
rejected; a typed binding resolves both.

**Options.**
- **(a) Same-type operands only.** Mixed cases are methods. Adding the rules above later is additive.
- **(b) Mixed operands under rules 1–5 now.**

### Compound assignment (`+=`)

Collections become copy-on-write values ([276](276-copy-on-write-collections.md)). Until 276 is built, `Array` is a
reference. `+=` has to be sound under both.

- **(a) A rewrite: `a += b` is `a = a + b`, with the target's base and index evaluated once.** `xs[f()] += 1`
  calls `f` once. The store goes through ordinary assignment, so barriers and mutation checks hold as for any
  assignment. Under each copy model:
  - collections as references (today): `+` builds a new collection and only `a` is rebound; other holders of the old one
    see no change;
  - copy-on-write values (276): `a` is dead when it is passed to `+` (a last use), so `+` receives an unshared
    buffer and appends in place, with no copy;
- **(b) A type may define `+=` as an in-place mutating operator,** an instance operator with `self` as the
  target. On a reference type it changes the object every holder sees, so `a += b` and `a = a + b` mean different
  things (Python's list `+=` is the known case). On a copy-on-write value it copies first when the buffer is
  shared, as any mutation does (Swift's `Array +=`). Through a class's struct field it meets 249 (the barrier) and 269.5 (rejected today).

### Derived comparison operators

Direct lowering makes every scalar comparison one machine instruction whichever way the others are defined.
For other types, `a > b` as `b < a`, `a <= b` as `!(b < a)` and `a != b` as `!(a == b)` cost the same as
hand-written forms after inlining. The choice is where the derived forms come from.

- **(a) Each type defines every operator it supports.** `a > b` on a type with only `<` is an error.
- **(b) The checker rewrites the missing ones** from `==` and `<`, swapping operands with care for evaluation
  order.
- **(c) `Comparable` and `Equatable` supply them as overridable defaults.** A type that conforms gets all four
  from `==` and `<`, and may define its own where it has a faster or more exact form (`Double`'s `<=` for NaN). A
  type that does not conform has only the operators it defines.

### Raised alongside

- **Single-expression functions returning implicitly**, which trailing-closure arguments make more common. A syntax
  question of its own, outside 274.

## Later steps: generic use

Drafted earlier and kept for 274.6 onward:
- `Equatable` (`==`), `Comparable` refining it (`<`, and `<=` with a default), `Hashable` refining `Equatable`.
  Arithmetic interfaces wait for a way to turn literals into `T`.
- `Hashable` shape: `fun hash() -> Int`, or a `Hasher` value threaded through (`fun hash(into h: Hasher) ->
  Hasher`), which lets the table own the seed and algorithm.
- Conformances written for the user: none, synthesized when a struct or enum declares the conformance (Swift),
  or always derived as shareability is.
- `Array<T>: Equatable` needs where-clauses (269.2).

## Steps

274.6 onward no longer waits on [123](123-move-semantics.md), which ended in a no-go: there are no move-only types,
and operator parameters are `let` values as all parameters are.


- **274.1** Agree the design. **Open:** Q2, compound assignment, derived comparisons.
- **274.2** Scalars as prelude structs (Q3); operator function declarations (Q1) in types and extensions.
- **274.3** The checker resolves operators to functions (Q2's lookup); scalars' operators move to the prelude
  with direct lowering (Q5); `&&`/`||` stay built in. The suite unchanged, and codegen identical on scalar code.
- **274.4** User-type operators: tests for struct, enum and class operators, both compile modes, across modules,
  and diagnostics.
- **274.5** Overflow and compound assignment as decided.
- **274.6** `Equatable` and `Comparable`; generic `max` and a sort, specialized and compiled once.
- **274.7** `Hashable`; the algorithm is picked with 124.
- **274.8** Synthesized conformances, if agreed.
- **274.9** Docs: `syntax.md`, `types.md`, `generics.md` §10, `interfaces.md` §8.

## Refs

`generics.md` §10; `interfaces.md` §6, §8; `TypeChecks.swift`; `ExtensionMerge.swift`; `support/Type.swift`;
[124](124-generic-hashmap.md); [183](183-precondition-bounds-checks.md); [269](269-generic-language-features.md).
