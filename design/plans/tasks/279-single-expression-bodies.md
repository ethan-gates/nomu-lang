# Single-expression bodies return their value

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** M · **Status:** not
started · **Source:** the missing-`return` bug ([266](266-missing-return.md), met again in
[276](276-copy-on-write-collections.md) 276.8), which this task replaces with the feature.

## What

A function or closure whose body is a single expression returns that expression's value, with no `return`:

```
fun double(x: Int) -> Int {
    x * 2
}
let g = { (v: Int) -> Int in v * 2 }
```

Today both compile with no diagnostic and trap or misbehave when called: the lowering ends such a body in
`unreachable` (266). A body of more than one statement that can reach its end without `return` stays an error,
266.1's check, folded in here.

## Why

Short functions and closures read as the value they compute. Closures passed to higher-order functions
([275](275-higher-order-functions.md)) are most often one expression.

## Open questions

For the design, after the survey:

- What counts as a single expression: an expression statement alone, or also `if` and `switch` in that position.
- A `Void` result: a body that is one call returning `Void`.
- Where the rule applies: free functions, methods, closures, actor handlers, computed properties.
- A closure's result type inferred from its one expression.
- Whether a longer body's last expression also returns, or only a single-expression body.

## Steps

- **279.1** Survey the state of the art, and agree the rule and any syntax (a language change, so it needs
  agreement before it is built).
- **279.2** The missing-`return` error for a body outside the rule, at the body's end (266.1).
- **279.3** The rule in the checker and the lowering. Suite cases for a function, a method and a closure, and for
  the error.

## Refs

[266](266-missing-return.md); `FunctionLowerer` (the `.unreachable` that ends such a body);
[275](275-higher-order-functions.md).
