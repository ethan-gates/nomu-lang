# A devirtualized call on a local box reads the value as boxed

**Avenue:** Risk · **Type/Lifecycle:** `compiler · bug` · **Size:** S · **Status:** not started · **Source:**
[276](276-copy-on-write-collections.md).5.1, while testing mutating requirements called through `any I`.

## What

Devirtualization (`Devirtualization.swift`) rewrites a requirement call on a box built in the same function to a
direct call whose receiver is the value that was boxed. It skips a mutating requirement on a value conformer, which
stays a witness call and writes into the box's payload. A later call on the same box that it does rewrite then reads
the value as it was when boxed, without the writes.

```nomu
interface Bumper {
  fun bump(k: Int)
  fun get() -> Int
}

struct Cnt: Bumper {
  var n: Int
  fun bump(k: Int) { n = n + k }
  fun get() -> Int { return n }
}

fun main() {
  let g: any Bumper = Cnt(n: 0)
  g.bump(k: 5)
  g.bump(k: 7)
  print(g.get())   // prints 0; 12 when `g` is passed through a function, so no call is rewritten
}
```

The pre-276 compiler prints 0 as well.

## Options

- Rewrite a call on a box only when no mutating requirement call on that box can precede it in the function.
- For a value conformer, pass the box's payload, loaded at the call, as the receiver.

## Refs

[276](276-copy-on-write-collections.md) (mutating calls through `any I` and their receivers, `c-types.md` §3.6).
