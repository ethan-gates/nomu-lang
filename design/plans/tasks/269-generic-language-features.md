# Generic language features

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · done` · **Size:** XL · **Status:** done
(269.1, 269.3–269.5); associated types moved to [118](118-associated-types.md) · **Source:**
[253](253-finish-generics.md) 253.10, moved out once 253's correctness work was done.

## What

What generics still cannot express. Each is a language change, so each needs a design and agreement before it is
built; each may become a task of its own when it is taken up.

## Steps

- **269.1** A method's own type parameters ([170](170-method-level-generics.md)). **Done** (170.1–170.5): instance
  and static, on generic and non-generic types, inferred at the call, specialized per combination, compiled once
  across modules. Open there: 170.6, an interface requirement with its own type parameters.
- **269.2** Associated types and where-clauses. **Moved** to [118](118-associated-types.md), a task of its own:
  it is a task's size (syntax, binding, witness tables, existentials, conditional conformance), and its design
  belongs with its first consumer, an iteration interface.
- **269.3** Operators as interface requirements: generic code cannot yet compare a `T` (`generics.md` §10).
  **Done** by [274](274-operators-as-functions.md), operators as functions: `Equatable` and `Comparable`. Hashing a
  `T` is [124](124-generic-hashmap.md).1's `Hashable`.
- **269.4** Static type-argument inference ([151](151-generic-type-methods.md)). **Done:** a static method of a
  generic type called without type arguments (`Box.make(v: 3)`) infers them as a generic function's call does,
  from the value arguments and then the expected type (`GenericInference.checkGenericCallArgs`/`checkGenericCall`),
  and the call is then the explicit form's, its callee typed at the inferred instantiation (an imported type's
  compiled-once call needs that). With nothing to infer from, the error names the parameter (`cannot infer type
  parameter 'T' of 'Holder.empty'`). Tests: a Sema test, and the suite cases `static-inference` (debug, release,
  `mono: edge`) on this module's types, an imported one and `Channel`.
- **269.5** Mutating calls on a class's struct field. **Done** by [276](276-copy-on-write-collections.md).5.2, with
  calls on elements and nested places.

## Refs

`generics.md`; [253](253-finish-generics.md).
