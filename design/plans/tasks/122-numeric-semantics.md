# Numeric semantics + overflow

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** M ·
**Status:** 122.1 done (Rust's overflow rule); 122.2–122.4 (the integer family, `Float`, conversions) need design
(high-stakes, permanent contract) · **Source:** deferred.md (stdlib track)

## What

The numeric-type contract — a high-stakes decision pulled out of the [stdlib track](120-stdlib-core.md):
- fixed-width integer types (`Int` / `Int8…64` / `UInt*`),
- **overflow behavior** — Rust's rules (122.1): `+ - *` trap in debug builds and wrap in release, a constant that
  overflows is a compile error, `&+ &- &*` wrap, smart shifts. [274](274-operators-as-functions.md) first chose
  Swift's (trap in every build),
- `Float` / `Double`,
- conversions (`.double` / `.int` exist, `double_core.nomu`).

## Current state

Overflow is built ([274](274-operators-as-functions.md).5.2, 122.1): on the integers `+ - *` trap on overflow in a
build with overflow checks (debug) and wrap without them (release), `/` and `%` trap on a zero divisor and on
`Int.min / -1` in every build, and `<<` `>>` are smart shifts; `&+ &- &* &<< &>>` wrap or mask. Left here: the wider integer family (`UInt16`, `UInt32`, the signed widths), `Float`, and conversions.
Each new scalar is declared in the prelude as the existing ones are ([274](274-operators-as-functions.md).6): a struct
whose one field is its `Builtin` machine type (`Builtin.UInt16`), with its comparison operator functions and
conformance.

## Phases

- **122.1 Overflow checks in debug builds only (Rust's rule).** **Done.** 274 chose Swift's rule, `+ - *` trapping
  in every build. Each check is a branch to a trap, an early exit that stops LLVM vectorizing a loop, and after it
  landed the loop kernels' counted loops ran 4.5–8× slower in release, polls or not ([117](117-loop-improvements.md)
  .2). Rust's rule trades that for silent wrapping in release: tests in debug builds catch an overflow, and release
  pays nothing.
  - **The rule.** `+ - *` and negation trap in a build with overflow checks and wrap without them; `/` and `%`
    trap on a zero divisor and on `Int.min / -1` in every build, as Rust's do; `&+ &- &*` wrap in every build, the
    way to say wrapping is meant. `+ - *` on integer constants that overflows (`9223372036854775807 + 1`, `200 +
    100` as `UInt8`) is a compile error in every build (`TypeChecks.checkConstantOverflow`, over literals and the
    constants made of them in one expression), so release never wraps an overflow the compiler saw.
  - **The setting.** `opt.overflow_checks`, Rust's `overflow-checks`: on by default, off in `release`; the
    `overflow_checks` config turns it on in a release build (`EgressArithmetic`). The prelude and the language
    workspace build as release, so their arithmetic wraps, as Rust's standard library's does.
  - **The cost recovered,** release, one carrier, median of 7 (`tools/loopbench.py`): `sum` 75.5 → 15.7 ms and
    `count` 129.7 → 15.7, vectorized again; `matmul` 99.9 → 40.6; `insertion` 62.6 → 54.0; `spectral` 4.9 → 3.1.
  - Suite: `arithmetic-wrap-*-release` (each of `+ - *`, negation, `UInt8`, `UInt64` wraps and goes on),
    `arithmetic-trap-add-release-checked`, `arithmetic-constant-overflow-*`; the debug `arithmetic-trap-*` cases
    and `arithmetic-trap-div*-release` keep trapping. `for-in-contract-control` builds with overflow checks.
- **122.2 The integer family.** `UInt16`, `UInt32` and the signed widths (`Int8`…`Int32`), each declared in the
  prelude as the existing scalars are. Needs design.
- **122.3 `Float`.** Needs design.
- **122.4 Conversions.** Between every pair of numeric types: which truncate, which trap, and their spelling
  (`.int`, `.double`, `.uint8`, `.uint64` exist). Needs design.

## Why consequential

Overflow policy is a safety + perf contract. Numbers are largely self-contained once overflow policy
is set.

## Roadmap assessment

Call out **numeric overflow** as its own high-stakes decision inside the stdlib track — it sets a
permanent contract.

## Refs

deferred.md "Standard library" (numeric sub-decision); [operator surface](113-operator-surface.md)
(wrapping decision, 2026-08-20); `double_core.nomu`.
