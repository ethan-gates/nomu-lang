# Synthesized conformances

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** M · **Status:** not started,
needs agreement · **Source:** [274](274-operators-as-functions.md).8, moved out once 274 built `Equatable` and
`Comparable`.

## What

Conformances the compiler writes for a type: `==` for a struct or enum whose fields all conform to `Equatable`,
`<` for one whose fields all conform to `Comparable` (field order, then case order), and later `hash` for
`Hashable` ([124](124-generic-hashmap.md).1). Today a type writes each operator function itself.

## Open

- **When:** a struct or enum that declares the conformance and defines none of its requirements gets them
  (Swift); or every eligible type conforms with no declaration, as shareability is derived (`concurrency.md` §5).
- **Order:** whether `<` by field declaration order is a sound default, or `Comparable` is synthesized for enums only
  (by case order) and written by hand for structs.
- **Generic types:** `Pair<T>: Equatable` when `T: Equatable` is conditional conformance, which waits for
  where-clauses ([269](269-generic-language-features.md).2) unless the conformance is derived structurally.

## Steps

- **280.1** Agree the design.
- **280.2** Build it, with suite cases for structs, enums, payloads and nesting, in both compile modes.

## Refs

[274](274-operators-as-functions.md); `interfaces.md` §6.1; `generics.md` §7 (the derived `shared` marker).
