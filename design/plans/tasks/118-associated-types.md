# Associated types + where-clauses on generics

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · done` · **Size:** L–XL · **Status:**
done: 118.1–118.4 built (checking, methods, defaults, across modules, specialization, compiled-once dictionaries, `where` on types and in interfaces, conditional conformance, constrained existentials); designed with [117](117-loop-improvements.md).1's iteration protocol,
its first consumer, which starts once every step here is done · **Source:** deferred.md (frontend surface group); was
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

## The first cut (agreed)

Associated types rather than generic interfaces (`interface Iterator<T>`): with a type parameter a conformer could
conform to `Iterator<Int>` and `Iterator<String>` both, which leaves `for` without one element type, and nested
cases (a sequence's iterator's element) need a parameter at every level.

```
interface Iterator {
    type Element
    fun next() -> Option<Element>
}

interface Sequence {
    type Iter: Iterator
    fun iterator() -> Iter
}

struct Countdown: Iterator {
    type Element = Int
    var n: Int
    fun next() -> Option<Int> { … }
}

fun sum<S: Sequence>(s: S) -> Int where S.Iter.Element == Int { … }
```

- **Declaration.** `type Name` in an interface's body declares an associated type; `type Name: I` (or `I & J`)
  bounds it. Two keywords join the language: `type` and `where`.
- **Binding.** A conformer names each one in its body, or in the extension that declares the conformance:
  `type Element = Int`. No inference from method signatures. A missing binding is an error naming the associated
  type and the interface; a binding that misses its bound is an error naming the bound.
- **Requirements.** Inside the interface, `Element` (and `Self.Element`) names the associated type; a conformer's
  witnesses are matched with it replaced by the binding.
- **Projections.** `T.Name` in type position, for a type parameter `T` bounded by an interface that declares
  `Name`, chained through bounds (`S.Iter.Element`). On a concrete type a projection is its binding.
- **Where-clauses** after a generic function's or method's signature, comma-separated: a conformance (`T.A: I`)
  and a same type (`T.A == U`, `U` a type or another projection). Inside the body a projection is an abstract type
  with its declared bounds, the clause's conformances, and equal to its same-type partner. At a call, each clause
  is discharged after inference, as bounds are (`generics.md` §3).
- **Constraint-only.** An interface that declares an associated type cannot be used as `any I` in the first cut,
  as one with a non-covariant `Self` cannot (`interfaces.md` §6).

## Steps

- **118.1 Syntax and checking.** The parser takes `type` declarations and bindings and `where` clauses; the
  checker binds, matches requirements, resolves projections and discharges clauses as above. Errors for a
  missing or ill-bounded binding, an unknown projection, a projection through a parameter with no bound declaring
  it, a failed clause, and `any I` of such an interface.
  - **118.1.1 Parsing.** **Done** (`ParserTests.testAssociatedTypes`). Keywords `type` and `where` (nothing in the stdlib, tests or benchmarks uses them as
    names). `type Name` and `type Name: I & J` in an interface; `type Name = T` in a struct, enum or class body
    and in a conformance extension; a `where` clause after a function's or method's signature; dotted projections
    in type position (`S.Iter.Element`; a one-dot name stays a module qualifier when its head is an imported
    module). No line-start rule for `type` members: extending those rules waits for agreement (`syntax.md` §2).
  - **118.1.2 The interface model.** **Done.** Associated types and their bounds on each interface; each
    conformance's bindings, checked for presence, bounds, duplicates and use; requirements matched with the
    bindings substituted. Registration rewrites a requirement's bare associated names to `Self.Name`
    (`AssociatedTypes.qualifyingAssociatedNames`), so every site resolving a requirement with a stand-in for `Self`
    gets the projection or the binding unchanged. An interface with associated types is constraint-only and gets
    no `any` witness table.
  - **118.1.3 Projections.** **Done** for functions. `Type.projection(base:name:)`; `T.Name` and chains
    (`S.Iter.Element`) resolved in `Sema.resolve`, checked against the base's bounds where they are known; a
    projection on a concrete type is its binding (`Sema.substitute` after inference too); member calls on a
    projection-typed value through the bounds its associated type declares.
  - **118.1.4 Where-clauses.** **Done** for free functions: resolved with the signature, applied inside the body
    (a same-type constraint replaces its projection, a conformance one adds bounds), discharged at each call after
    inference. Suite: `associated-types` (debug, release, GC stress) and ten `associated-type-error-*` cases
    (`tests/fixtures/associated_types`, `associated_type_errors`).
  - **118.1.5 Methods and defaults.** **Done.** `where` clauses on methods: a generic type's (on its parameters), and
    a method's own, instance or static; each call path discharges them (`genericMethodSig`, `ownGenericSig`). A
    default body names the interface's associated types bare, or through `Self`, which a default body may now write
    in a local annotation (`Sema.defaultContext`). A generic static method on a non-generic type is also emitted
    compiled once, which 118.3 covers.
  - **118.1.6 Across modules.** **Done.** The `.nmi` carries an interface's associated types, a type's bindings, and
    a signature's projections and `where` clause (optional fields, so an older `.nmi` decodes). A projection keeps its
    path where its head is a type parameter, `Self` or an associated type (`renderType`'s heads); a module qualifier
    is still dropped, so on import a dotted path is always a projection, and the driver's origin encoding leaves it
    and an interface's bare associated names alone. Bindings' bounds are checked once every conformance is
    recorded, since a binding may name a type declared, or listed in a `.nmi`, after its conformer. Suite:
    `associated-types-modules` (debug, release). An exported generic whose body uses a projection is compiled once
    in its module too (118.3).
- **118.2 Specialized lowering.** **Done.** Monomorphize replaces each projection with the conformer's binding
  (`NOIRModule.associatedBindings`, an imported type's included), so specialized code sees only concrete types.
- **118.3 Compiled-once lowering.** **Done.** A compiled-once copy (an exported generic, a generic type's methods,
  a generic static method) takes each projection its signature and body use as a parameter of its own, named by
  its path (`S.Iter`, `S.Iter.Element`) and bounded by what its associated type declares (`NOIRModule.
  associatedTypeBounds`): Monomorphize's `resolveType` makes the parameter while erasing, and `eraseFunc` appends
  it after the declared ones, so the existing dictionary words (a VWT and size, a PWT per bound) carry it. The
  recipe lists the projections (`DictionaryRecipe.projections`), and a caller with concrete types computes their
  arguments from the conformers' bindings (`requestDictionary`). A witness table's thunk reads a requirement's
  `Self.Element` as the conformer's binding (`withSelf`), passing it by buffer as it passes `Self`. A same-type
  `where` clause can make a slot's result or argument concrete where the slot passes it by buffer: the call reads
  the result out of, or spills the argument into, a buffer (`erasedWitnessCall`). The reserved type-witness slot
  stays unused. Suite: `associated-types-erased` (debug through the compiled-once copies, GC stress, release).
- **118.4 After the first cut.** Syntax agreed:

  ```
  struct Pair<S: Sequence>: Equatable where S.Iter.Element: Equatable { … }
  interface Sequence {
      type Element
      type Iter: Iterator where Iter.Element == Element
      fun iterator() -> Iter
  }
  extension Box: Equatable where T: Equatable { … }
  fun drain(it: any Iterator<Element = Int>) { … }
  ```

  - **118.4.1 `where` on a generic type.** **Done.** After its conformance clause, before the body (Swift's place).
    It is checked where a value of the type is constructed (`GenericInference.inferredTypeArgs`, a struct's,
    class's or enum's; every value comes from one, so a written `Pair<Int>` needs no check of its own), and holds in
    the type's members, with a method's own clause merged in (`Sema.typeWhere`, `WhereEnv.merged`). An operator on a
    projection-typed operand is looked up in the projection's bounds, a clause's included. The `.nmi` carries it.
    Found along the way, outside 118: an imported generic type over an empty struct fails the layout check, before
    118 too ([282](282-imported-generic-empty-struct.md)).
  - **118.4.2 Constraints inside an interface.** **Done.** A `where` clause on an associated type, `type Iter:
    Iterator where Iter.Element == Element`, resolved over `Self` at registration (`Sema.interfaceConstraints`). A
    conformer's bindings must meet it (`checkBindings`, with `AssociatedTypes.concretized`). In generic code a
    projection one names, through a bound of any ancestor of its path, is its partner (`S.Iter.Element` is
    `S.Element`, `AssociatedTypes.impliedSameType` in `whereApplied`), and a conformance one adds to its bounds. The
    `.nmi` carries it. Suite: `associated-type-constraints` (two modules; debug through the compiled-once copies,
    GC stress, release) and two error cases.
  - **118.4.3 Conditional conformance.** **Done** for struct, enum and class types. `extension Box: Equatable where
    T: Equatable { … }`: a `where` clause may now constrain a type parameter (`Sema.paramBounds`). The conformance
    holds for an application whose arguments meet the condition (`Sema.conditionalConformances`, read by
    `typeConforms`, recursively for `Box<Box<Int>>`); the extension's methods take the condition as their `where`
    clause, discharged at each call, an operator's too (`OperatorFunc.whereClauses`). A static method takes it as
    bounds on its parameters; an instance method carries it (`NOIRFunc.condition`), so Monomorphize makes it only
    for an instance that calls it or whose witness table needs it, and its compiled-once copy and recipe hold the
    condition's witness tables. The `.nmi` carries each condition (`InterfaceType.conditions`). Suite:
    `conditional-conformance` (two modules; debug, GC stress, release) and three error cases. The builtin
    `Array` takes no extension yet, conditional or not: that arrives with its `Sequence` conformance in 117.1.1,
    and its conditional conformances with it (its parameter is `T`).
  - **118.4.4 `any` with fixed associated types.** **Done.** `any Iterator<Element = Int>`: every associated type
    fixed. It is an interface of its own (`Iterator<Element=Int>`), the base's requirements with `Self.Element` as
    the fixed type, made where its type is first resolved (`TypeResolution.resolveConstrainedExistential`, in
    `Sema.interfaceStore`, which `resolve` may add to), so the `any` machinery (witness tables, boxing, dispatch)
    serves it unchanged. A type conforms to it when it conforms to the base with those bindings, a generic one's
    included (`NOIRGen.coerce`). A path through a fixed type (`Self.A.X`) in a requirement is reported. The `.nmi`
    and the driver's import encoding carry the fixed types. Fixed along the way: an `any` witness-table thunk typed
    a requirement's generic application (`Option<Int>`) as a pointer where the conformer returns the specialized
    value, so any `any I` with such a requirement failed LLVM verification, before 118 too (`methodThunk` and
    `propThunk` now type through `withSelf`). Found, outside 118: a value boxed as `any I` is shared under
    mutation ([283](283-existential-value-semantics.md)). Suite: `associated-types-any` (debug, GC stress,
    release), the two-module `associated-type-constraints`, and three error cases.

  With 118 done, the suite passes: the fast tier (826 cases), and the full tier three times (4,343 cases, the 38
  associated-type and conditional-conformance cases among them).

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
