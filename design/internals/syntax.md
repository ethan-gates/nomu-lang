# Surface Syntax

**Status:** working draft. The home for Nomu's surface-syntax principles — the shape of the language as written. Status tags: **Decided**, **Open**.

**API scope:** concrete spellings here are Swift-shaped illustrations, not commitments. Syntax is the least consequential axis (below); the point of this doc is the *principles* that govern surface choices, not a locked grammar.

---

## 1. Principles

- **Swift-like surface** — trailing-closure syntax, `case .foo(let x)` matching, interfaces instead of `of`-style subclassing. — **Decided.**
- **One canonical way to write each thing.** Resist adding a second form for occasional convenience. — **Decided (principle).**

The author likes Swift's simple, elegant surface and dislikes Nim's accreted oddities. Every "convenient shorthand" is a future "why are there two closure syntaxes" complaint — so the discipline is one canonical form per concept. Syntax is the least consequential of the author's gripes; don't over-invest early, and don't let a shorthand earn its way in just because it saves a keystroke.

---

## 2. Layout rules

Nomu's grammar is mostly brace/keyword-delimited, not newline-significant — statements need no separators. There are two exceptions, both **inside a type body** (`struct`/`enum`/`class`/`actor`), where a declaration keyword must be the **first token on its line**:

- **`fun` members** — a method declaration begins its own line. (T3, 2026-07-23)
- **`var` fields** — a field declaration begins its own line: two fields may not share a line, and a field may not share the opening-brace line. (2026-07-23)

So this is invalid:

```
struct Point { var x: Int var y: Int }   // ✗ 'var' must begin a new line
```

and this is the canonical form:

```
struct Point {
    var x: Int
    var y: Int
}
```

Enforced in the parser via token line numbers (the lexer discards newlines). Enum `case` declarations and local `let`/`var` bindings inside function bodies are **not** subject to this rule.

**Status: Open / under discussion.** These two rules were introduced alongside T3. The broader question — whether Nomu adopts a general "one declaration (or statement) per line" layout discipline, and how far it reaches (cases, local bindings, statements) — is unsettled and wants a dedicated decision. Until then, keep line-start rules minimal and agreed, and don't extend them without agreement.

---

## 3. What is settled elsewhere

Surface decisions that belong to a subsystem live with that subsystem, so the syntax here stays a set of principles rather than a scattered grammar:

- **Bindings** (`let`/`var`, field-level immutability) — `memory-model.md` §4.
- **Types** (`struct`/`enum`/`class`, `switch`/`case` matching) — `types.md` §2, `memory-model.md` §2.
- **Interfaces** (`interface`, `extension`, `any`, `&`) — `interfaces.md`. Keyword spellings there are tentative.
- **Closures** (trailing-closure syntax, `$0`/`$1` shorthand, capture lists) — `concurrency.md` §6, surface **Decided (2026-07-16)**, Swift-shaped, frontend-adjustable without semantic impact.
- **Concurrency keywords** — the "shareable" spelling and actor surface are open (`concurrency.md`). `fiber` is the working keyword, on trial; `task` is the joinable form (`concurrency.md` §8). `select` is Go's statement (`concurrency.md` §4).
- **Attributes** — none exist yet. If added, an attribute changes compiler behavior and program characteristics (performance, diagnostics) and leaves program behavior alone: deleting one must not change what a correct program does. User-facing levers belong in the main syntax, and placement and ownership stay inferred.
- **Modules, packages, visibility** — `../language/modules.md`. Visibility prefix modifiers
  `private`/`internal`/`package`/`public` on declarations (`internal` = unmarked default); imports
  `import foo`, `import foo/bar`, `import foo as baz`, `import pkg/…` (`pkg` = current package),
  `public import` (re-export), `test import` (white-box test access); path separator `/`,
  lowercase-identifier path components. — **Decided.**
- **Operators** — the shipped set and its precedence:
  - Arithmetic `+ - * / %`, wrapping `&+ &- &*`, comparison `== != < > <= >=`, bitwise `& | ^`, shift `<< >>`,
    masking shift `&<< &>>`, the range `..<`, prefix `- ! ~`; each arithmetic, wrapping, bitwise and shift operator
    has a compound assignment (`+=`, `&<<=`). `&+ &- &*` sit with `+ - *`, `&<< &>>` with the shifts.
  - **Integer overflow (Rust's rules):** in a build with overflow checks (`opt.overflow_checks`: debug, or release
    with the `overflow_checks` config) `+ - *` trap when the result does not fit (signed on `Int`, unsigned on
    `UInt8` and `UInt64`), and so does negating `Int.min`; without them (release) they wrap. `+ - *` on integer
    constants that overflows is a compile error in every build. `/` and `%` trap on a zero divisor and on
    `Int.min / -1` in every build. `&+ &- &*` wrap in every build, and say that wrapping is meant
    (`plans/tasks/122-numeric-semantics.md` 122.1). `<<` and `>>` are smart shifts: a count at or past the width gives 0, or the sign fill for `>>`
    on `Int`, and a negative count shifts the other way; `&<<` and `&>>` mask the count to the width. Unsigned
    values have no prefix `-`. A trap prints `fatal error: arithmetic overflow` or `fatal error: division by zero`
    and aborts. — **Decided.**
  - **Compound assignment:** `a += b` is `a = a + b`, the target's base and index evaluated once; a type that
    defines `+=` as an instance function (`fun +=(rhs: Vec)`) gets that instead, which changes the target in place.
    `Array`'s `+=` appends. — **Decided.**
  - Precedence, loosest to tightest: comparison < `..<` < `|` < `^` < `&` < shift < additive < multiplicative < prefix < postfix. Bitwise and shift bind **tighter** than comparison (Go-style), so `x & mask == 0` reads as `(x & mask) == 0`. `..<` does not chain, and `0..<n - 1` is `0..<(n - 1)`.
  - **Range:** `a..<b` is the half-open range, `Int`'s operator function in the prelude, returning a `Range`; `..` and
    `...` are errors that name it (`plans/tasks/117-loop-improvements.md` 117.1.2). — **Decided.**
  - `&` is bitwise-and in expression position and interface composition (`any A & B`) in type position — the two parse contexts are separate. `<<`/`>>` are recombined from two adjacent `<`/`>` tokens in the parser, so nested generic closes (`Box<Box<Int>>`) are unaffected.
  - `- ! ~` desugar in Sema to binary forms (`0 - x`, `x == false`, `x ^ allOnes`), so no unary node reaches NOIR/SSAIR.
  - **Operator functions:** a type defines an operator as a `static fun` named by its token, in its body or an
    extension: `static fun +(lhs: Vec, rhs: Vec) -> Vec`, prefix `static fun -(v: Vec) -> Vec`. The operators are
    the arithmetic, comparison, bitwise, shift and range ones above, and prefix `- ! ~`; `&&` and `||` stay built in.
    One takes one parameter for a prefix operator and two for the others, takes the enclosing type as one of
    them, and returns `Bool` when it is a comparison; a type may define one operator for several parameter types.
    There is no way to declare a new operator. An interface requires one the same way (`static fun <(lhs: Self, rhs:
    Self) -> Bool`, `interfaces.md` §6.1). — **Decided.**
  - **Resolution:** an operator with an operand of a user type is a call of one of these functions; on two scalars
    it is the built-in operation, but for `..<`, which calls the scalars' own functions (`Int`'s); `&&` and `||` are
    built in on `Bool` only. The candidates are the functions of
    the two operand types; the operands are typed first and the expected type picks nothing; an exact match on both
    parameter types wins, and two matches are an error. An untyped number literal or a leading-dot case takes its
    type from the other operand's candidates, preferring the literal's default type (`Int`, `Double`) when several
    fit. Checking stays linear in the expression's size (`plans/tasks/274-operators-as-functions.md`, Q2). —
    **Decided.**
  - Open: grouping parentheses `(a + b)` do not parse yet (`plans/tasks/114-grouping-parens.md`).
- **Iteration and associated types** — agreed: `for x in e { … }` over a `Sequence` and the range operator `a..<b`
  (`loops.md`, `plans/tasks/117-loop-improvements.md` 117.1; the prelude's `Iterator` and `Sequence` are built,
  117.1.1, `a..<b`, 117.1.2, and `for`, 117.1.3); `type` declarations and bindings and `where` clauses (built, `plans/tasks/118-associated-types.md`).
  Keywords `for`, `type`, `where`; `..<` sits between comparison and `|` in precedence, non-associative. A `where`
  clause also follows a generic type's conformance
  clause, an associated type (`type Iter: Iterator where Iter.Element == Element`) and a conformance extension
  (`extension Box: Equatable where T: Equatable`); an existential fixes associated types, `any Iterator<Element =
  Int>` (118.4). — **Decided.**
- **Identifiers and source text** — identifiers are ASCII, `[A-Za-z_][A-Za-z0-9_]*`. Comments and string
  literals take any UTF-8; a non-ASCII character anywhere else is a lexical error. Unicode identifiers would
  bring normalization, confusable-character policy and non-ASCII symbol mangling; ASCII names with
  non-English comments and strings cover most of the need, and admitting Unicode later breaks no code.
  — **Decided.**
- **String literals** — two forms, both lowering to the same literal (the `String` type/representation is
  `plans/tasks/121-string-utf8-model.md`):
  - `"…"` single-line, with escapes `\n` `\t` `\\` `\"` (an unknown escape is the following byte, literally).
    A raw newline inside `"…"` is allowed and becomes part of the string.
  - `"""…"""` **block literals**, Swift-style: the opening `"""` is followed by a newline, the closing `"""`
    sits on its own line, and the whitespace before it is stripped from every content line; the
    delimiter-adjacent newlines are dropped and a bare `"` needs no escape. — **Decided.**

---

## 4. Open questions

- **Keyword spellings** — `shareable` (`concurrency.md`), `extension` (`interfaces.md`), the `interface` vs `protocol` choice (largely settled on `interface`), and the actor message-handler keyword. Tracked in their home docs; kept adjustable while the models settle.
- **TODO — hold a dedicated syntax discussion and write the grammar.** One deliberate pass over the surface: settle how far the line-start discipline extends (§2 — enum `case`, local bindings, statements), resolve the open keyword spellings above, and produce a full formal grammar. Several surface choices have accreted ad hoc (the `fun`/`var` line-start rules); this is the checkpoint to make them coherent rather than incremental. Deferred until the surface has proven out on real programs.
