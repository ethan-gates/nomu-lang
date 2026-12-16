# An imported generic type over an empty struct fails the layout check

**Avenue:** Risk · **Type/Lifecycle:** `bug · open` · **Size:** S · **Status:** open · **Source:** found building
[118](118-associated-types.md).4.1

## What

A generic type from another module, instantiated with a struct that has no fields, stops the build:

```
// lib
package struct Holder<T> {
    let v: T
}
// main
struct Empty { }
Holder(v: Empty())
```

`error: internal: struct …lib@Holder<Empty> is 1 bytes in its LLVM layout but 0 in the value layout`
(`LLVMGenLayoutCheck.swift`). The compiler before 118 (`after-281`) fails the same way. The same type in one module
builds.

## Steps

- **282.1** Find which side is wrong: an empty struct's LLVM type takes a byte where the value layout gives it none,
  in an imported instance's layout only. Fix it, with a suite case for an imported generic over an empty struct.

## Refs

`src/llvmgen/LLVMGenLayoutCheck.swift`; `src/midend/ssair/sources/Layout.swift`; the scratch repro in 118's
`associated_types_erased` fixture history (its `EvenSeq` took a field to avoid this).
