# Numeric semantics + overflow

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · needs-design` · **Size:** M ·
**Status:** needs-design (high-stakes, permanent contract) · **Source:** deferred.md (stdlib track)

## What

The numeric-type contract — a high-stakes decision pulled out of the [stdlib track](120-stdlib-core.md):
- fixed-width integer types (`Int` / `Int8…64` / `UInt*`),
- **overflow behavior** — agreed in [274](274-operators-as-functions.md): Swift's rules (`+ - *` trap in every build,
  `&+ &- &*` wrap, smart shifts),
- `Float` / `Double`,
- conversions (`.double` / `.int` exist, `double_core.nomu`).

## Current state

Overflow is built ([274](274-operators-as-functions.md).5.2): on the integers `+ - *` trap on overflow in every
build, `/` and `%` on a zero divisor and on `Int.min / -1`, and `<<` `>>` are smart shifts; `&+ &- &* &<< &>>` wrap
or mask. Left here: the wider integer family (`UInt16`, `UInt32`, the signed widths), `Float`, and conversions.
Each new scalar is declared in the prelude as the existing ones are ([274](274-operators-as-functions.md).6): a struct
whose one field is its `Builtin` machine type (`Builtin.UInt16`), with its comparison operator functions and
conformance.

## Why consequential

Overflow policy is a safety + perf contract. Numbers are largely self-contained once overflow policy
is set.

## Roadmap assessment

Call out **numeric overflow** as its own high-stakes decision inside the stdlib track — it sets a
permanent contract.

## Refs

deferred.md "Standard library" (numeric sub-decision); [operator surface](113-operator-surface.md)
(wrapping decision, 2026-08-20); `double_core.nomu`.
