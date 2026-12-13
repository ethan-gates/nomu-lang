# Associated types + where-clauses on generics

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** L–XL · **Status:**
needs-design; nothing built; deferred until [117](117-loop-improvements.md).1's iteration protocol needs it,
and designed with it · **Source:** deferred.md (frontend surface group); was
[269](269-generic-language-features.md).2

## What

Associated types on interfaces (`associatedtype`) and `where` clauses on generic bounds.

Relatively frontend/sema-focused (type-checking + witness layout), though associated types add real
type-system depth: existentials carrying associated types, path-dependent types.

## Scope

- **Syntax** (needs agreement): an associated type in an interface, a projection (`T.Element`) in signatures, and
  `where` clauses.
- **Binding**: how a conformer names its associated type. Swift infers it from the conformer's method
  signatures, a known source of complexity and slow checking; naming it in the conformance is the stricter
  choice.
- **Witness tables and dictionaries**: the associated type's value witness table in the reserved type-witness
  slot (`interfaces.md` §8), compiled once and across modules.
- **Monomorphization**: `T.Element` substituted with the conformer's type.
- **Existentials**: `any I` for an interface with an associated type needs constrained existentials
  (`any Sequence<Int>`); a first cut can leave such interfaces as constraints only.
- **Where-clauses**: on associated types (`where T.Element: Comparable`); conditional conformance
  (`Array<T>: Equatable where T: Equatable`) is a sizable piece of its own.

A narrow first cut: associated types named in the conformance, constraint-only interfaces, where-clauses on
associated types. That suffices for an iteration interface; conditional conformance and `any` follow.

## Consumers

[117](117-loop-improvements.md).1's iteration protocol for `for … in`, [120](120-stdlib-core.md)'s sequence and
collection interfaces, [124](124-generic-hashmap.md)'s `Hashable` on arrays, and
[280](280-synthesized-conformances.md)'s conformances on generic types (conditional conformance).

## Roadmap assessment (three-head)

**One-liner pointer (leaning yes)** — type-system depth; frontend-focused but architecturally real
for the generics model.

## Dependencies & triggers

- **Depends on:** the M5 generics + interfaces model (present).
- **Enables:** richer stdlib interfaces (e.g. an iterator/sequence with an associated element type —
  ties to [`for … in`](117-loop-improvements.md) and [stdlib-core](120-stdlib-core.md)).

## Refs

deferred.md "Frontend surface features"; `generics.md`, `interfaces.md`.
