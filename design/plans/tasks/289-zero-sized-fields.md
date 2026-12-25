# Zero-sized fields beside other fields: the LLVM layout disagrees with the value layout

**Avenue:** Risk · **Type/Lifecycle:** `bug · layout` · **Size:** S–M · **Status:** not started ·
**Source:** found in [288](288-select-stack-move.md), writing the `enum-layouts/empty_fields` fixture.

## What

A zero-sized type (an empty struct, as the prelude's `Void` is) takes no bytes in the value layout (`ShapeEnv`),
and its LLVM storage is a byte (`LLVMGenLayout.structType` gives an empty struct `{ i8 }`). Beside another field
the two layouts disagree, and the layout check rejects the program, in debug and release, before 287 too:

- `case pair(e: Empty, n: Int)` (tagged): "enum Lead case pair field 1 (Int) is at byte 8 in its LLVM layout but
  at 0 in the value layout";
- `case cat(e: Empty, c: Cat)` beside `case dog(d: Dog)` (spare bits): the same, for `c`;
- `case obj(e: Empty, o: Box)` beside a payload-free case (over the reference's extra inhabitants): "enum Held is
  16 bytes in its LLVM layout but 8 in the value layout"; with 287.3's code the build stops earlier, at
  "enum Held has no extra inhabitants for its cases".

A field alone works: an `Option<Empty>`, and a case whose only field is empty (`enum-layouts/empty_fields`); a
`Task<Void>`'s result is one. The check stops the compile, so nothing is miscompiled. A struct or payload holding a
`Void` beside other fields needs this, as would a generic container of `Void` values (a dictionary used as a set).

## Work

- **289.1** Decide the representation, so the two layouts agree: an empty type with no LLVM storage and no
  scalars, or a byte in the value layout as well (Swift gives an empty type size 0 and stride 1).
- **289.2** Build it; cases for an empty field beside others in a struct, a class, and each enum layout.
