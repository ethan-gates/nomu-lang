# A value boxed as `any I` is shared under mutation

**Avenue:** Risk · **Type/Lifecycle:** `bug · open` · **Size:** M · **Status:** open · **Source:** found building
[118](118-associated-types.md).4.4

## What

A struct boxed as an existential keeps one box for every copy of the existential, so a mutating requirement called
through one copy changes the others:

```
interface Counter { fun bump() -> Int }
struct C: Counter { var n: Int  fun bump() -> Int { n += 1; return n } }
fun twice(c: any Counter) -> Int { var x = c; let a = x.bump(); return x.bump() }
let one: any Counter = C(n: 0)
twice(c: one)   // 2
twice(c: one)   // 4; a value would give 2 again
```

The compiler before 118 (`after-281`) does the same. It matters for `any Iterator<Element = Int>` (118.4.4): an
existential iterator drained twice is empty the second time.

## Steps

- **283.1** Give a boxed value its value semantics: copy the box when a copy of the existential is mutated, as
  arrays copy their buffer ([276](276-copy-on-write-collections.md)), or copy it where `var x = c` takes it. Decide
  with the copy-on-write machinery's marking; a suite case for a mutating requirement through two copies.

## Refs

`NOIRGen.coerce` (boxing), `LLVMGenWitness.makeAnyBox`, `design/internals/interfaces.md` §5.1.
